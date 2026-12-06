# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/participant_projector"
require "samagotchi/web/participant_stream_filter"
require_relative "support/participant_stream_session"

# The projector's own contract; its line, key-block and blind logic is the
# stream filter's specs' (spec/web/participant_view_spec.rb) and the
# recorded session's golden (spec/web/participant_stream_golden_spec.rb),
# through the frame cutter.
RSpec.describe Samagotchi::ParticipantProjector do
  let(:viewer) { ParticipantStreamSession.viewer }
  let(:session) { ParticipantStreamSession.build }

  it "gives symbol-keyed events, a symbol type, never the owner's event_seq; keeps the last as source_seq" do
    projector = described_class.new(viewer)
    out = session[:events].flat_map { |event| projector.event(event) }
    expect(out).not_to be_empty
    out.each do |event|
      expect(event[:type]).to be_a(Symbol)
      expect(event.keys).to all(be_a(Symbol))
      expect(JSON.generate(event)).not_to include("event_seq")
    end
    expect(projector.state[:source_seq]).to eq(session[:events].last["event_seq"])
  end

  it "takes symbol-keyed owner events as string-keyed ones" do
    strings = described_class.new(viewer)
    symbols = described_class.new(viewer)
    session[:events].each do |event|
      expect(symbols.event(JSON.parse(JSON.generate(event), symbolize_names: true))).to eq(strings.event(event))
    end
  end

  it "ends a turn it joined blind with a reset event after the boundary, the frame cutter's RESYNC bytes" do
    projector = described_class.new(viewer)
    expect(projector.event({ "type" => "generation_chunk", "text" => "QUJD\n" })).to eq([])
    expect(projector.state).to include(blind: true, withheld: true)
    out = projector.event({ "type" => "turn_completed", "turn_id" => "t1", "event_seq" => 9 })
    expect(out).to eq([{ type: :turn_completed, turn_id: "t1" }, { type: :reset }])
    expect(projector.state).to include(blind: false, withheld: false, source_seq: 9)
    filter = Samagotchi::Web::ParticipantStreamFilter.new(viewer)
    expect(filter.send(:frame, nil, described_class::RESYNC, nil)).to eq(Samagotchi::Web::ParticipantStreamFilter::RESYNC)
  end

  it "goes blind on a lost input and says it holds a line, never the line" do
    projector = described_class.new(viewer, blind: false)
    projector.event({ "type" => "turn_started", "turn_id" => "t1" })
    projector.event({ "type" => "generation_chunk", "text" => "half a SECRET-LINE" })
    expect(projector.state).to include(holding: true)
    expect(projector.state.values.map(&:to_s).join).not_to include("SECRET-LINE")
    expect(projector.lost!).to eq([])
    expect(projector.state).to include(blind: true, holding: false, withheld: true)
  end

  it "gives a session's conversation turn by turn as ParticipantView.messages gives it whole" do
    messages = [{ "role" => "user", "content" => "a", "turn_id" => "t1" },
                { "role" => "assistant", "content" => "Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD" },
                { "role" => "assistant", "content" => "REstd\n-----END RSA PRIVATE KEY-----\ndone" },
                { "role" => "user", "content" => "b", "turn_id" => "t2" },
                { "role" => "assistant", "content" => "Begin:\n-----BEGIN EC PRIVATE KEY-----\nMHQC" },
                { "role" => "user", "content" => "c", "turn_id" => "t3" },
                { "role" => "assistant", "content" => "plain" }]
    whole = Samagotchi::Web::ParticipantView.messages(messages, viewer)
    turns = messages.slice_before { |message| message["turn_id"] }.to_a
    by_turn = turns.flat_map { |turn| described_class.new(viewer).turn_items(turn) }
    expect(by_turn).to eq(JSON.parse(JSON.generate(whole), symbolize_names: true))
    expect(JSON.generate(by_turn)).not_to include("QUJD", "REstd", "MHQC")
  end
end
