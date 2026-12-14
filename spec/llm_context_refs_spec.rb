# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_refs"
require "samagotchi/working_set_steer"
require_relative "support/test_kernel"
require_relative "support/edit_cases"

RSpec.describe Samagotchi::LLMContextRefs do
  let(:chat) { EditCases.chat_entries(EditCases.base_history) }

  it "names a tool result by its id, a step by one of its results, and any other entry by position and check" do
    expect(described_class.resolve(chat, "t2")).to eq(described_class::Output.new(ref: "t2", index: 5, id: "t2"))
    expect(described_class.resolve(chat, "step:t2")).to eq(described_class::Step.new(ref: "step:t2", model: 4, results: [[5, "t2"]]))
    answer = chat.index { |entry| entry[:content].to_s.start_with?("Config is parsed") }
    ref = described_class.entry_ref(chat, answer)
    expect(ref).to match(/\A##{answer}:[0-9a-f]{4}\z/)
    expect(described_class.resolve(chat, ref)).to eq(described_class::Entry.new(ref: ref, index: answer))
    expect(described_class.resolve(chat, "b7f2e")).to eq(described_class::Batch.new(ref: "b7f2e"))
  end

  it "names every result of a native batch step, and counts a position as ToolIds does without a system head" do
    native = EditCases.native_entries(EditCases.batch_history, :gemma4)
    expect(described_class.resolve(native, "step:t3").results).to eq([[5, "t2"], [5, "t3"]])

    headless = chat.drop(1)
    expect(described_class.entry_ref(headless, 0)).to start_with("#1:")
    expect(described_class.resolve(headless, described_class.entry_ref(headless, 0)).index).to eq(0)
  end

  it "refuses a ref that no longer fits, the system prompt, a part of a step, and a step chi can't name" do
    answer = chat.index { |entry| entry[:content].to_s.start_with?("Config is parsed") }
    ref = described_class.entry_ref(chat, answer)
    moved = chat.dup.insert(1, { role: "user", content: "new" })
    refusal = ->(conversation, name) { described_class.resolve(conversation, name).why }

    expect(refusal.call(moved, ref)).to eq("the conversation changed: list again")
    expect(refusal.call(chat, "##{answer}:0000")).to eq("the conversation changed: list again")
    expect(refusal.call(chat, described_class.entry_ref(chat, 0))).to eq("the system prompt: edit the memories or AGENTS.md instead")
    expect(refusal.call(chat, described_class.entry_ref(chat, 2))).to eq("the whole step or nothing")
    expect(refusal.call(chat, described_class.entry_ref(chat, 3))).to eq("a tool result: name it by its id (ids look like t42)")
    expect(refusal.call(chat, "t99")).to eq("no output with that id in context")
    legacy = chat.map { |entry| entry.except(:tool_ids) }.each_with_index.map { |e, i| i == 3 ? e.merge(tool_ids: ["t1"]) : e }
    legacy[5] = legacy[5].except(:tool_ids)
    legacy[4] = legacy[4].merge(tool_calls: legacy[4][:tool_calls] + [{ id: "x", name: "read", arguments: {} }])
    legacy.insert(6, { role: "tool_response", content: "[read] x", tool_call_id: "x", tool_ids: ["t9"] })
    expect(refusal.call(legacy, "step:t9")).to eq("an older session's output that chi can't name")
  end

  it "copies the derived words from the working set's refusal" do
    expect("nothing to drop: #{described_class::WORDS[:derived]}")
      .to eq(Samagotchi::WorkingSetSteer::Refused::MESSAGES[:derived])
  end

  it "checks the same in the stored session and in a native turn's copy (thought blocks stripped, both branches)" do
    kernel = test_kernel
    thought = "#{Samagotchi::ModelProfile::GEMMA_THOUGHT_CHANNEL_OPEN}pondering#{Samagotchi::ModelProfile::GEMMA_THOUGHT_CHANNEL_CLOSE}"
    stored = [{ role: "system", content: "s" }, { role: "user", content: [{ type: "text", text: "hi" }] },
              { role: "model", content: "#{thought}The answer.", thinking: "x", edits: { "self" => { "kind" => "drop" } } },
              { role: "user", content: "next" }, { role: "model", content: "<think>hm</think>\nQwen answer." }]
    [nil, 0].each do |keep_from|
      copy = kernel.send(:sanitize_history, stored, keep_thought_from: keep_from)
      [1, 2, 4].each do |index|
        expect(described_class.entry_ref(copy, index)).to eq(described_class.entry_ref(stored, index)), "#{keep_from}/#{index}"
      end
    end
    stripped = kernel.send(:sanitize_history, stored)
    expect(stripped.map { |entry| entry[:content] }).not_to eq(stored.map { |entry| entry[:content] })
  end
end
