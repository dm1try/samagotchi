# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_side"
require "samagotchi/llm_context_batch"
require_relative "support/edit_cases"

# messages-edit P2b (design 13): LLMContextView.side, the conversation as a
# side request reads it. Hidden or masked entries (a drop or a replace in
# force) come as the model reads them, with nothing of the original left;
# forgets and stale stubs are not applied; no entry moves.
RSpec.describe "LLMContextView.side" do
  let(:history) { EditCases.base_history }
  let(:chat) { EditCases.chat_entries(history, thinking: true) }
  let(:answer) { chat.index { |entry| entry[:content].to_s.start_with?("Config is parsed") } }
  let(:question) { chat.index { |entry| entry[:content] == "And where is it validated?" } }

  def side(conversation) = Samagotchi::LLMContextView.side(conversation)

  def batch(conversation, kind, refs, note: "n", actor: "user", text: nil)
    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: Array(refs), text: text)], note: note
    )
    result = Samagotchi::LLMContextBatch.call(conversation, request, actor: actor, now: "2026-12-15T10:00:00.000Z")
    raise "refused: #{result.refused}" unless result.refused.empty?
  end

  def ref(index) = Samagotchi::LLMContextRefs.entry_ref(chat, index)

  it "is the same Array when nothing is hidden or masked (a forget too)" do
    expect(side(chat)).to equal(chat)
    batch(chat, :forget, "t2", actor: "model")
    EditCases.applied!(chat)
    expect(side(chat)).to equal(chat)
  end

  it "gives a masked message as the model reads it, marked, with no edit, image or display of the original" do
    chat[question] = chat[question].merge(images: [{ path: "a.png" }], display: "shown")
    batch(chat, :replace, ref(question), note: "API key", actor: "plugin:redact", text: "Where is [redacted] validated?")
    copy = side(chat)[question]

    expect(copy).to eq(role: "user", content: "(edited by redact: API key)\nWhere is [redacted] validated?", hidden: true)
    expect(chat[question][:content]).to eq("And where is it validated?")
  end

  it "gives a dropped answer as its stub line, without its thinking, saved blocks or refs" do
    chat[answer] = chat[answer].merge(display: "Config shown", display_refs: [{ "at" => 1 }])
    batch(chat, :drop, ref(answer), note: "old answer", actor: "plugin:loop-guard")
    copy = side(chat)[answer]

    expect(copy).to eq(role: "model", content: "(dropped by loop-guard: old answer)", hidden: true)
  end

  it "leaves a dropped step's entries empty and marked, its call gone, every other entry as stored" do
    batch(chat, :drop, "step:t2", note: "repeated read", actor: "plugin:loop-guard")
    copies = side(chat)

    expect(copies.size).to eq(chat.size)
    model = chat.index { |entry| Array(entry[:tool_calls]).any? { |call| call[:id] == "t2" } }
    expect(copies[model]).to eq(role: "model", content: "", left_out: true, hidden: true)
    expect(copies[model + 1]).to include(content: "", left_out: true, hidden: true, tool_call_id: "t2")
    expect(copies[model + 1]).not_to have_key(:edits)
    # The result before it is sent as stored: no note line in a side copy.
    expect(copies[model - 1]).to equal(chat[model - 1])
    expect(Samagotchi::LLMContextView.side_text(chat).size).to eq(chat.size - 2)
  end

  it "keeps the call of a step the view sends in its safe form, and stubs only its result" do
    batch(chat, :drop, "t2", note: "noise")
    copies = side(chat)
    model = chat.index { |entry| Array(entry[:tool_calls]).any? { |call| call[:id] == "t2" } }

    expect(copies[model]).to equal(chat[model])
    expect(copies[model + 1]).to include(content: "[read] #{Samagotchi::LLMContextEdit::DROP_STUB}", hidden: true)
  end

  it "keeps a forget's edit on a result whose other run is dropped, and sends the forgotten run whole" do
    native = EditCases.native_entries(EditCases.batch_history, :gemma4)
    result = native.index { |entry| entry[:tool_ids] == %w[t2 t3] }
    batch(native, :forget, "t2", actor: "model")
    EditCases.applied!(native)
    batch(native, :drop, "t3", note: "noise")
    copy = side(native)[result]

    expect(copy[:content]).to eq(["[read] A", "[read] #{Samagotchi::LLMContextEdit::DROP_STUB}"]
                                   .join(Samagotchi::ToolResponse::SEPARATOR))
    expect(copy[:edits].keys).to eq(["t2"])
    expect(copy[:hidden]).to be(true)
  end

  # chi's cut saves space, it hides nothing: a side request reads the whole text.
  it "is the same Array with only a cut by chi, and a drop beside it leaves the cut output whole and unmarked" do
    EditCases.cut!(chat, "t2" => "(removed by chi)")
    expect(side(chat)).to equal(chat)
    expect(Samagotchi::LLMContextView.hidden_edits(chat)).to be_empty

    batch(chat, :drop, "t3", note: "noise")
    copies = side(chat)
    cut = chat.index { |entry| entry[:tool_ids] == ["t2"] }
    dropped = chat.index { |entry| entry[:tool_ids] == ["t3"] }

    expect(copies[cut]).to equal(chat[cut])
    expect(copies[dropped]).to include(hidden: true)
    expect(Samagotchi::LLMContextView.hidden_edits(chat).map { |found| found[1] }).to eq(["t3"])
  end

  it "reads the cut run whole when the entry's other run is dropped" do
    native = EditCases.native_entries(EditCases.batch_history, :gemma4)
    result = native.index { |entry| entry[:tool_ids] == %w[t2 t3] }
    EditCases.cut!(native, "t2" => "(removed by chi)")
    batch(native, :drop, "t3", note: "noise")

    expect(side(native)[result][:content]).to eq(["[read] A", "[read] #{Samagotchi::LLMContextEdit::DROP_STUB}"]
                                                   .join(Samagotchi::ToolResponse::SEPARATOR))
  end
end
