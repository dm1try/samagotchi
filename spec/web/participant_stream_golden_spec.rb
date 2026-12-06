# frozen_string_literal: true

require "spec_helper"
require "digest"
require "json"
require "tmpdir"
require "support/worker_fixtures"
require "support/test_kernel"
require "support/bridge_parts"
require "support/toy_audience"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/participants_watch"
require "samagotchi/participant_audience"
require_relative "../support/participant_stream_session"

# A participant's stream, byte for byte (characterization): a recorded
# session's owner events (ParticipantStreamSession) through the worker's
# participant audience on a real Bridge: the bytes chi web pipes to their
# page unchanged. The stream that joined before the session's first event
# whole; the stream resumed from each of its audience cursors by its
# digest. The audience's epoch and the viewer's grant id are written as EP
# and p_viewer; heartbeats are left out. From every cursor, no output
# holds key text.
#
# Regenerate only after an intended change to what a participant streams:
#   UPDATE_GOLDENS=1 bundle exec rspec spec/web/participant_stream_golden_spec.rb
RSpec.describe "a participant's stream: a recorded session through the participant audience (golden)" do
  include BridgeParts
  include WorkerFixtures
  include Samagotchi::Testing::Waiting

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:path) { File.expand_path("../fixtures/participant_stream/goldens.json", __dir__) }
  let(:root) { File.realpath(Dir.mktmpdir("participant-golden")) }
  let(:state_dir) { File.join(root, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: ParticipantStreamSession::CWD).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  let(:grant) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Ana", state_dir: state_dir).grant }
  let(:recorded) { ParticipantStreamSession.build(author: grant.author) }
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }

  before do
    WebMock.allow_net_connect! if defined?(WebMock)
    @clients = []
  end

  after do
    @clients.each(&:stop)
    @bridge&.stop
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.rm_rf(root)
  end

  def start
    session.messages = [recorded[:messages].first.transform_keys(&:to_sym)]
    engine.session = session
    hold_worker(session_dir)
    watch = Samagotchi::ParticipantsWatch.new(session_id: -> { session.id }, state_dir: -> { state_dir })
    audiences = Samagotchi::Bridge::Audiences.new(poll_interval: 0.05).register(
      Samagotchi::ParticipantAudience.registration(watch: watch, cwd: ParticipantStreamSession::CWD, secrets: -> { [] },
                                                   session_dir: -> { session_dir })
    )
    @bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: session.id,
                                     heartbeat_interval: 30, audiences: audiences).start
    @port, @secret = JSON.parse(File.read(File.join(session_dir, "bridge.json"))).values_at("port", "secret")
  end

  def stream(cursor: nil)
    query = URI.encode_www_form(viewer: grant.id, **(cursor ? { from_seq: cursor } : {}))
    ToyAudience::Client.new(@port, @secret).tap { |c| @clients << c }.stream("/session/#{session.id}/audience/participant/stream?#{query}")
  end

  # The recorded session's owner events, each turn's end with its own
  # messages appended (the Engine's end).
  def feed
    log = engine.event_log
    messages = recorded[:messages].map { |message| message.transform_keys(&:to_sym) }
    ranges = Samagotchi::Bridge::TurnRanges.of(messages).to_h { |range| [range.id, range] }
    recorded[:events].each do |event|
      event = JSON.parse(JSON.generate(event), symbolize_names: true).except(:event_seq).merge(type: event["type"].to_sym)
      range = Samagotchi::Events::TURN_END.include?(event[:type]) && ranges[event[:turn_id]]
      next log.notify(event) unless range

      log.synchronize do
        session.messages = messages[0...range.to]
        log.notify(event.merge(kept_from: range.from, kept_to: range.to))
      end
    end
  end

  # The cold stream, joined before the first event, once the session's
  # last turn has settled and streamed.
  def cold_stream
    start
    cold = stream
    cold.wait_frames(1)
    feed
    last = recorded[:events].last
    wait_for("the last turn settled") { @bridge.audiences.instance("participant", grant.id)&.turn(last["turn_id"]) }
    wait_for("the last turn's end in the stream", seen: -> { cold.frames.map(&:event) }) do
      cold.frames.any? { |frame| frame.event == last["type"] }
    end
    cold
  end

  # A stream's bytes, its frames only (no heartbeat), the epoch and the
  # viewer's id written stably.
  def bytes(client, epoch)
    body = client.raw.split("\r\n\r\n", 2).last.to_s
    frames = body.split("\r\n\r\n").reject { |frame| frame.start_with?(":") }.map { |frame| "#{frame}\r\n\r\n" }.join
    frames.gsub("-#{epoch}", "-EP").gsub(grant.id, "p_viewer")
  end

  # Each cursor's resumed stream: {cursor => bytes}.
  def resumed_from_every_cursor(cold, epoch)
    cursors = cold.frames.map(&:id).compact
    cursors.each_with_index.to_h do |cursor, index|
      resumed = stream(cursor: cursor)
      resumed.wait_frames(cold.frames.size - index - 1) unless index == cursors.size - 1
      sleep 0.02 # sleep-ok: the replay after the cursor is written at once; nothing more comes
      out = bytes(resumed, epoch)
      resumed.stop
      [cursor.sub("-#{epoch}", "-EP"), out]
    end
  end

  it "streams what it streamed when pinned, cold and from every audience cursor, with no key text from any" do
    cold = cold_stream
    epoch = cold.frames.first.id.split("-").last
    resumed = resumed_from_every_cursor(cold, epoch)
    got = { "cold" => bytes(cold, epoch), "cursor_digests" => resumed.transform_values { |out| Digest::SHA256.hexdigest(out) } }
    File.write(path, "#{JSON.pretty_generate(got)}\n") if ENV["UPDATE_GOLDENS"] == "1"
    golden = JSON.parse(File.read(path))
    expect(got["cold"]).to eq(golden["cold"])
    expect(got["cursor_digests"]).to eq(golden["cursor_digests"])
    expect(got["cursor_digests"].size).to be > 20
    [["cold", got["cold"]], *resumed].each do |where, out|
      ParticipantStreamSession::KEY_TEXT.each { |leak| expect(out).not_to include(leak), "#{where}: #{leak}" }
    end
  end
end
