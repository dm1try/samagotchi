# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/turn_note"
require "samagotchi/answer_display"
require "samagotchi/bridge/turn_ranges"
require "samagotchi/session"
require "samagotchi/llm/chat_loop"
require_relative "support/fake_chat_adapter"
require_relative "support/test_kernel"

# A failed-turn note's marker (TurnNote::FAILED_KEY, KEPT_KEY: codes beside
# its words) is display only, survives what rebuilds a conversation, and is
# what the readers take first; an older chi's note reads by its words.
RSpec.describe "a failed-turn note's marker" do
  include TestKernel

  let(:note) { Samagotchi::TurnNote.failed("HTTP 500 marker-summary", steps: 2) }

  it "is display only: nothing model-facing sees it" do
    expect(Samagotchi::AnswerDisplay.strip(note)).to eq(note.except(:failed, :kept))
  end

  it "round-trips a save and a load" do
    Dir.mktmpdir do |dir|
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: dir)
      session.messages = [{ role: "user", content: "go" }, note]
      session.save(state_dir: dir)
      loaded = Samagotchi::Session.load(session.id, state_dir: dir)
      expect(Samagotchi::TurnNote.failure(loaded.messages.last)).to eq(summary: "HTTP 500 marker-summary", kept: 2)
    end
  end

  it "survives a real ChatLoop turn, and the request carries the note's text only" do
    adapter = FakeChatAdapter.new(FakeChatAdapter.text("next answer"))
    kernel = test_kernel
    backend = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter)
    messages = [{ role: "user", content: "go" }, note, { role: "user", content: "again" }]
    result = backend.complete(messages: messages, model_name: "m", on_stream_event: ->(_) {},
                              context: run_context(settings: kernel.turn_settings, tools: kernel.tools))

    kept = result.conversation.find { |m| m[:content] == note[:content] }
    expect(Samagotchi::TurnNote.failure(kept)).to eq(summary: "HTTP 500 marker-summary", kept: 2)
    sent = adapter.requests.first[:messages].find { |m| m[:content].to_s.include?("marker-summary") }
    expect(sent.keys.map(&:to_s)).not_to include("failed", "kept")
    expect(adapter.requests.to_s.scan("marker-summary").size).to eq(1)
  end

  it "tells a rolled-back failure's note from a kept one by the marker, by the words for an older note" do
    rolled = Samagotchi::TurnNote.failed("down", restored: true)
    rolled_back = ->(message) { Samagotchi::Bridge::TurnRanges.send(:rolled_back?, message) }

    expect([rolled, note].map(&rolled_back)).to eq([true, false])
    expect([rolled.except(:failed), note.except(:failed, :kept)].map(&rolled_back)).to eq([true, false])
    expect(rolled_back.call(rolled.merge(content: "[SYSTEM: reworded]"))).to be(true)
  end
end
