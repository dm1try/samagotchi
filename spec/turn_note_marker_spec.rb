# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/turn_note"
require "samagotchi/answer_display"
require "samagotchi/bridge/turn_ranges"
require "samagotchi/session"
require "samagotchi/llm/chat_loop"
require_relative "support/fake_chat_adapter"
require_relative "support/test_backend"

# A failed-turn note's marker (TurnNote::FAILED_KEY, KEPT_KEY: codes beside
# its words) is display only, survives what rebuilds a conversation, and is
# what the readers take first; an older chi's note reads by its words.
RSpec.describe "a failed-turn note's marker" do
  include TestBackend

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

  it "keeps lost facts on save and reload, but strips their marker from the payload" do
    lost = Samagotchi::TurnNote.failed("lost summary", restored: true, steps: 2, files: %w[a], tasks: %w[t1])
    Dir.mktmpdir do |dir|
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: dir)
      session.messages = [lost]
      session.save(state_dir: dir)
      loaded = Samagotchi::Session.load(session.id, state_dir: dir)
      expect(loaded.messages.last[:lost]).to eq(steps: 2, files: %w[a], tasks: %w[t1])
      expect(Samagotchi::AnswerDisplay.strip(loaded.messages.last)).not_to have_key(:lost)
    end

    adapter = FakeChatAdapter.new(FakeChatAdapter.text("next answer"))
    tool_host = test_tool_host
    backend = test_chat_loop(tool_host, adapter: adapter)
    result = backend.complete(messages: [lost, { role: "user", content: "again" }], model_name: "m",
                              on_stream_event: ->(_) {}, context: run_context(settings: tool_host.turn_settings, tools: tool_host.tools))
    saved = result.conversation.find { |message| message[:content] == lost[:content] }
    expect(saved[:lost]).to eq(steps: 2, files: %w[a], tasks: %w[t1])
    payload = adapter.requests.first[:messages].find { |message| message[:content] == lost[:content] }
    expect(payload.keys.map(&:to_s)).not_to include("lost")
  end

  it "survives a real ChatLoop turn, and the request carries the note's text only" do
    adapter = FakeChatAdapter.new(FakeChatAdapter.text("next answer"))
    tool_host = test_tool_host
    backend = test_chat_loop(tool_host, adapter: adapter)
    restored = Samagotchi::TurnNote.failed("restored-marker-summary", restored: true, steps: 2, files: %w[a])
    messages = [{ role: "user", content: "go" }, note, restored, { role: "user", content: "again" }]
    result = backend.complete(messages: messages, model_name: "m", on_stream_event: ->(_) {},
                              context: run_context(settings: tool_host.turn_settings, tools: tool_host.tools))

    kept = result.conversation.find { |m| m[:content] == note[:content] }
    expect(Samagotchi::TurnNote.failure(kept)).to eq(summary: "HTTP 500 marker-summary", kept: 2)
    saved_restored = result.conversation.find { |m| m[:content] == restored[:content] }
    expect(saved_restored).to include(restored: true)
    expect(saved_restored).not_to have_key(:kept)
    sent = adapter.requests.first[:messages]
    marked = sent.find { |m| m[:content] == note[:content] }
    restored_sent = sent.find { |m| m[:content] == restored[:content] }
    expect(marked).not_to be_nil
    expect(restored_sent).not_to be_nil
    expect(marked.keys.map(&:to_s)).not_to include("failed", "kept")
    expect(restored_sent.keys.map(&:to_s)).not_to include("failed", "restored")
  end

  it "reads restored status from its marker, falling back to words for older notes" do
    rolled_back = Samagotchi::TurnNote.failed("rolled-back summary", restored: true)
    legacy = Samagotchi::TurnNote.message(
      "#{Samagotchi::TurnNote::FAILED}legacy summary. #{Samagotchi::TurnNote::RESTORED}"
    )
    kept = Samagotchi::TurnNote.failed("kept summary", steps: 2)

    expect(rolled_back).to include(restored: true)
    expect(Samagotchi::TurnNote.restored_failure([rolled_back])).to eq("rolled-back summary")
    expect(Samagotchi::TurnNote.restored_failure([rolled_back.merge(content: "[SYSTEM: reworded]")]))
      .to eq("rolled-back summary")
    expect(Samagotchi::TurnNote.restored_failure([legacy])).to eq("legacy summary")
    expect(Samagotchi::TurnNote.restored_failure([kept])).to be_nil
  end

  it "tells a rolled-back failure's note from a kept one by the marker, by the words for an older note" do
    rolled = Samagotchi::TurnNote.failed("down", restored: true)
    rolled_back = ->(message) { Samagotchi::Bridge::TurnRanges.send(:rolled_back?, message) }

    expect([rolled, note].map(&rolled_back)).to eq([true, false])
    expect([rolled.except(:failed), note.except(:failed, :kept)].map(&rolled_back)).to eq([true, false])
    expect(rolled_back.call(rolled.merge(content: "[SYSTEM: reworded]"))).to be(true)
  end
end
