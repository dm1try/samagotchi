# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "support/participants_bundle"
require_relative "support/participant_stream_session"
require_relative "support/participant_chain"
require "samagotchi/bridge/audience_never_list"

# The participant's stages before the never-list and the gate (core's input
# filter, the participants bundle's projector, core's text guard: ParticipantChain); the
# line, key-block and blind logic is spec/participant_projector_lines_spec.rb's, and the recorded session's
# golden through the participant audience
# (spec/web/participant_stream_golden_spec.rb).
RSpec.describe "the participant audience's stages before the never-list (ParticipantChain)" do
  let(:viewer) { ParticipantStreamSession.viewer }
  let(:session) { ParticipantStreamSession.build }

  it "gives symbol-keyed events, a symbol type, never the owner's event_seq" do
    projector = ParticipantChain.new(viewer)
    out = session[:events].flat_map { |event| projector.event(event) }
    expect(out).not_to be_empty
    out.each do |event|
      expect(event[:type]).to be_a(Symbol)
      expect(event.keys).to all(be_a(Symbol))
      expect(JSON.generate(event)).not_to include("event_seq")
    end
  end

  it "takes symbol-keyed owner events as string-keyed ones" do
    strings = ParticipantChain.new(viewer)
    symbols = ParticipantChain.new(viewer)
    session[:events].each do |event|
      expect(symbols.event(JSON.parse(JSON.generate(event), symbolize_names: true))).to eq(strings.event(event))
    end
  end

  it "withholds the text of a turn it joined blind, to the boundary (with core's text guard)" do
    projector = ParticipantChain.new(viewer)
    expect(projector.event({ "type" => "generation_chunk", "text" => "QUJD\n" })).to eq([])
    expect(projector.state).to include(blind: true)
    out = projector.event({ "type" => "turn_completed", "turn_id" => "t1", "event_seq" => 9 })
    expect(out).to eq([{ type: :turn_completed, turn_id: "t1" }])
    expect(projector.state).to include(blind: false)
  end

  it "goes blind at a reset and says it holds a line, never the line (with core's text guard)" do
    projector = ParticipantChain.new(viewer, blind: false)
    projector.event({ "type" => "turn_started", "turn_id" => "t1" })
    projector.event({ "type" => "generation_chunk", "text" => "half a SECRET-LINE" })
    expect(projector.state).to include(holding: true)
    expect(projector.state.values.map(&:to_s).join).not_to include("SECRET-LINE")
    expect(projector.event({ "type" => "reset" })).to eq([{ type: :reset }])
    expect(projector.state).to include(blind: true, holding: false)
  end

  it "gives a session's conversation turn by turn as it gives it whole (with core's text guard)" do
    messages = [{ "role" => "user", "content" => "a", "turn_id" => "t1" },
                { "role" => "assistant", "content" => "Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD" },
                { "role" => "assistant", "content" => "REstd\n-----END RSA PRIVATE KEY-----\ndone" },
                { "role" => "user", "content" => "b", "turn_id" => "t2" },
                { "role" => "assistant", "content" => "Begin:\n-----BEGIN EC PRIVATE KEY-----\nMHQC" },
                { "role" => "user", "content" => "c", "turn_id" => "t3" },
                { "role" => "assistant", "content" => "plain" }]
    whole = ParticipantChain.new(viewer).turn_items(messages)
    turns = messages.slice_before { |message| message["turn_id"] }.to_a
    by_turn = turns.flat_map { |turn| ParticipantChain.new(viewer).turn_items(turn) }
    expect(by_turn).to eq(whole)
    expect(JSON.generate(by_turn)).not_to include("QUJD", "REstd", "MHQC")
  end

  it "gives a turn named automatic as an automatic prompt without its text, as ParticipantView.messages does" do
    messages = [{ "role" => "user", "content" => "remind me SECRET-PROMPT", "turn_id" => "t1", "at" => "2026-11-08T10:00:00Z" },
                { "role" => "assistant", "content" => "Reminded." },
                { "role" => "user", "content" => "b", "turn_id" => "t2" },
                { "role" => "assistant", "content" => "plain" }]
    projector = ParticipantChain.new(viewer)
    automatic = Set["t1"]
    items = messages.slice_before { |message| message["turn_id"] }.flat_map { |turn| projector.turn_items(turn, automatic: automatic) }
    expect(items.first).to eq(role: "user", at: "2026-11-08T10:00:00Z", content: "", automatic: true, turn_id: "t1")
    expect(items[1]).to include(role: "assistant", content: "Reminded.")
    expect(items[2]).to include(role: "user", content: "b", turn_id: "t2")
    expect(items[2]).not_to have_key(:automatic)
    expect(JSON.generate(items)).not_to include("SECRET-PROMPT")
    whole = Samagotchi::Web::ParticipantView.messages(messages, viewer, automatic: automatic)
    expect(items).to eq(JSON.parse(JSON.generate(whole), symbolize_names: true))
    expect(ParticipantsBundle.projector_class.new.turn_items(whole)).to eq(items)
    expect(projector.turn_items(messages.first(2)).first).to include(content: "remind me SECRET-PROMPT", turn_id: "t1")
  end

  # Every type it passes is ParticipantView.event's, without the owner's
  # event_seq; the viewer's own turn's start with its enqueued id.
  it "gives every passed type as ParticipantView.event does, without the owner's event_seq" do
    own = { "client_id" => "participant:abc", "enqueued_id" => "e1", "author" => viewer.author }
    samples = {
      "turn_started" => { "turn_id" => "t1", "prompt" => "go", "origin" => own, "author" => viewer.author, "at" => "2026-11-08T10:00:00Z" },
      "turn_completed" => { "turn_id" => "t1", "verify" => true, "revises" => { "turn_id" => "t0" } },
      "turn_canceled" => { "turn_id" => "t1" }, "turn_failed" => { "turn_id" => "t1" },
      "verdict_recorded" => { "verdict" => { "anchor" => { "turn_id" => "0b6b7c3e-1f2a-4c5d-8e9f-0a1b2c3d4e5f", "quote" => "q" }, "verdict" => "confirmed",
                                             "reason" => "r", "check_turn_id" => "t2" } },
      "generation_completed" => { "iteration" => 1, "speed" => { "decode_tps" => 40.0, "source" => "server" } },
      "context_status" => { "usage" => { "estimated_pct" => 3.0 }, "bucket" => "under20" },
      "working_set_updated" => { "items" => [{ "kind" => "file", "key" => "/work/proj/a.rb", "tokens" => 300, "count" => 2 }],
                                 "at" => 5 },
      "generation_retrying" => { "iteration" => 1 },
      "tool_call_completed" => { "iteration" => 1, "call_index" => 0, "activity" => { "status" => "ok" } },
      "turn_enqueued" => own.merge("prompt" => "mine"), "turn_dequeued" => { "enqueued_id" => "e1" },
      "prompt_restored" => { "prompt" => "again", "origin" => own },
      "input_merged" => { "origins" => [own] },
      "question_requested" => { "pending_question" => { "kind" => "approval" } },
      "question_answered" => {}, "question_cancelled" => {}, "continue_offered" => {}, "continue_resolved" => {},
      "snapshot" => {}, "reset" => {}
    }
    expect(samples.keys + %w[generation_chunk tool_call_started]).to match_array(Samagotchi::Web::ParticipantView::EVENTS.keys)
    samples.each do |type, fields|
      event = { "type" => type, "event_seq" => 7, **fields }
      out = ParticipantChain.new(viewer, blind: false).event(event)
      shown = Samagotchi::Web::ParticipantView.event(event, viewer)
      expect(shown).not_to be_nil, type
      expected = JSON.parse(JSON.generate(shown.except("event_seq")), symbolize_names: true).merge(type: type.to_sym)
      expected[:enqueued_id] = "e1" if type == "turn_started"
      expect(out.first).to eq(expected), type
      # Core's never-list takes nothing a participant reads.
      expect(Samagotchi::Bridge::AudienceNeverList.new(audience: "participant").strip(out.first)).to eq(out.first), type
    end
  end
end
