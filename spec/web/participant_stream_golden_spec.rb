# frozen_string_literal: true

require "spec_helper"
require "digest"
require "json"
require "samagotchi/web/participant_stream_filter"
require_relative "../support/participant_stream_session"

# A participant's stream, byte for byte (characterization): a recorded
# session's frames (ParticipantStreamSession) through chi web's filter as a
# stream reads them (blind from its cursor), pinned before the filter's
# logic moved into Participants::Projector, which must keep it identical.
# Cursor 0 whole, at three chunk splits and with frame-level noise (pings,
# an unnamed type, a frame that isn't JSON, a Bridge reset mid-turn); every
# other cursor by its digest. From every cursor, no output holds key text.
#
# Regenerate only after an intended change to what a participant streams:
#   UPDATE_GOLDENS=1 bundle exec rspec spec/web/participant_stream_golden_spec.rb
RSpec.describe Samagotchi::Web::ParticipantStreamFilter, "a recorded session's stream (golden)" do
  let(:path) { File.expand_path("../fixtures/participant_stream/goldens.json", __dir__) }
  let(:session) { ParticipantStreamSession.build }
  let(:events) { session[:events] }

  def stream(bytes, size: nil)
    filter = described_class.new(ParticipantStreamSession.viewer)
    return filter.call(bytes) unless size

    bytes.b.scan(/.{1,#{size}}/mn).sum("") { |piece| filter.call(piece) }
  end

  def actual
    whole = stream(ParticipantStreamSession.bytes(events))
    {
      "cursor_0" => whole,
      "noisy" => stream(ParticipantStreamSession.noisy_bytes(events)),
      "cursor_digests" => (0..events.size).to_h do |cursor|
        [cursor.to_s, Digest::SHA256.hexdigest(stream(ParticipantStreamSession.bytes(events, cursor: cursor)))]
      end
    }
  end

  it "streams what it streamed when pinned, from every cursor" do
    got = actual
    File.write(path, "#{JSON.pretty_generate(got)}\n") if ENV["UPDATE_GOLDENS"] == "1"
    golden = JSON.parse(File.read(path))
    expect(got["cursor_0"]).to eq(golden["cursor_0"])
    expect(got["noisy"]).to eq(golden["noisy"])
    got["cursor_digests"].each do |cursor, digest|
      expect(digest).to eq(golden["cursor_digests"][cursor]), "cursor #{cursor}"
    end
    expect(got["cursor_digests"].keys).to eq(golden["cursor_digests"].keys)
  end

  it "streams the same whatever the chunk split" do
    bytes = ParticipantStreamSession.bytes(events)
    whole = stream(bytes)
    [1, 7, 4096].each { |size| expect(stream(bytes, size: size)).to eq(whole), "chunks of #{size}" }
  end

  it "holds no key text from any cursor" do
    (0..events.size).each do |cursor|
      out = stream(ParticipantStreamSession.bytes(events, cursor: cursor))
      ParticipantStreamSession::KEY_TEXT.each { |leak| expect(out).not_to include(leak), "cursor #{cursor}: #{leak}" }
    end
    noisy = stream(ParticipantStreamSession.noisy_bytes(events))
    ParticipantStreamSession::KEY_TEXT.each { |leak| expect(noisy).not_to include(leak), "noisy: #{leak}" }
  end
end
