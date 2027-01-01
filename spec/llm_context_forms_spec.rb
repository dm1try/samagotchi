# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_forms"
require_relative "support/edit_cases"

# What the page's Model's view draws in place of each edited part
# (LLMContextForms, messages-edit P4b): the texts LLMContextView sends, by
# entry and by output id, and each edit's place in the list.
RSpec.describe Samagotchi::LLMContextForms do
  let(:items) { EditCases.base_history }
  let(:chat) { EditCases.chat_entries(items) }
  let(:forget) { %i[forget] }

  def build(strategy = Samagotchi::LLMContextView::NONE) = described_class.build(chat, strategy: strategy)

  it "is empty with no edits" do
    result = build(forget)
    expect(result).to be_empty
    expect(result.summary).to eq(count: 0, stubs: 0, waiting: 0)
  end

  it "gives a forgotten step's first result its stub and the others left out, and an old answer its stub line" do
    EditCases.edit!(chat, items, forgets: [{ steps: %w[t1 t2 t3], note: "dead end" }])
    answer = EditCases.entry_index(chat, items[5][1])
    op = Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: [Samagotchi::LLMContextRefs.entry_ref(chat, answer)])
    Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "old survey"), actor: "model",
                                                                                                         now: "2026-12-15T09:30:00.000Z")
    EditCases.applied!(chat)

    result = build(forget)
    sent = Samagotchi::LLMContextView.new(strategy: forget).messages(chat)

    expect(result.outputs["t1"][:text]).to start_with("(forgotten) dead end").and include("2 more steps left out")
    expect(result.outputs["t2"]).to include(left_out: true, who: "the agent", kind: "forget", order: 1)
    expect(result.outputs["t3"]).to include(left_out: true)
    expect(result.entries.keys).to eq([answer])
    expect(result.entries[answer]).to include(text: sent[answer][:content], who: "the agent", order: 2)
    expect(result.outputs["t4"]).to be_nil
    expect(result.summary).to eq(count: 2, stubs: 0, waiting: 0)
    # Off the forget setting nothing the agent forgot is sent so: nothing to draw.
    expect(build).to be_empty
  end

  it "puts a dropped step's note on the result before it, naming the edit, and a masked message's text" do
    EditCases.edit!(chat, items, drops: [{ steps: %w[t3], note: "repeat", by: "plugin:loop-guard" }])
    user = EditCases.entry_index(chat, items[1][1])
    op = Samagotchi::LLMContextBatch::Op.new(kind: :replace, refs: [Samagotchi::LLMContextRefs.entry_ref(chat, user)],
                                             text: "Find where the [redacted] is parsed.")
    Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "key masked"), actor: "plugin:redact")

    result = build
    drop = result.list.edits.find { |edit| edit.who == "loop-guard" }

    expect(result.outputs["t3"]).to include(left_out: true, edit: drop.id, who: "loop-guard")
    expect(result.outputs["t2"]).to eq(added: Samagotchi::LLMContextEdit.steps_line("plugin:loop-guard", "repeat", 1), for: [drop.id])
    expect(result.entries[user][:text]).to eq("(edited by redact: key masked)\nFind where the [redacted] is parsed.")
    expect(result.entries[user]).to include(who: "redact", kind: "replace")
  end

  it "leaves an edit that waits for the turn's end out (it changes nothing sent), and lists it as waiting" do
    op = Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: ["t1"])
    Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "later"), actor: "model")

    result = build(forget)
    expect(result.outputs).to eq({})
    expect(result.summary).to eq(count: 0, stubs: 0, waiting: 1)
  end

  it "ignores the ids the forget setting puts before every output" do
    op = Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t2"])
    Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "n"), actor: "user")

    result = build(forget)
    expect(result.outputs.keys).to eq(["t2"])
    expect(result.outputs["t2"][:text]).to eq(Samagotchi::LLMContextEdit::DROP_STUB)
  end

  it "gives a cut output the pointer the model reads, by chi, under every strategy" do
    EditCases.cut!(chat, "t2" => "(removed by chi)")

    [Samagotchi::LLMContextView::NONE, forget].each do |strategy|
      expect(build(strategy).outputs).to match("t2" => include(text: "(removed by chi)", who: "chi", kind: "cut", order: 1))
    end
  end
end
