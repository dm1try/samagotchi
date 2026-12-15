# frozen_string_literal: true

require "spec_helper"
require "samagotchi/revise_drop"
require "samagotchi/revise_anchor"
require "samagotchi/edits_command"
require "samagotchi/llm_context_forget"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/anthropic_messages"
require_relative "support/test_kernel"
require_relative "support/fake_chat_adapter"
require_relative "support/edit_cases"

# messages-edit P6: after a Revise, the old answer is not sent. chi drops
# the revised turn's final answer (by: chi, "revised in turn N") on the
# messages the Revise turn keeps; its opening and its steps stay sent.
RSpec.describe Samagotchi::ReviseDrop do
  let(:v1) { "123e4567-e89b-12d3-a456-426614174010" }
  let(:v2) { "123e4567-e89b-12d3-a456-426614174011" }
  let(:v3) { "123e4567-e89b-12d3-a456-426614174012" }
  let(:old_answer) { "Config is parsed in lib/config.rb (Config.parse), called from lib/engine.rb:12." }
  let(:new_answer) { "lib/config.rb parses it." }
  let(:kernel) do
    k = test_kernel
    allow(k).to receive(:strip_model_thought) { |text| text.to_s }
    k
  end

  # EditCases' base history (turns 1 and 2, turn 1 with three steps) with
  # turn ids and times, and turn 3: a Revise of turn 1 that completed.
  def kept(thinking: false, revised: v1)
    entries = EditCases.chat_entries(EditCases.base_history, thinking: thinking)
    users = entries.each_index.select { |i| entries[i][:role] == "user" }
    entries[users[0]] = entries[users[0]].merge(turn_id: v1, at: ago(900))
    entries[users[1]] = entries[users[1]].merge(turn_id: v2, at: ago(600))
    entries + [{ role: "user", content: "shorter", turn_id: v3, revises: { turn_id: revised },
                 at: ago(300) },
               { role: "model", content: new_answer }]
  end

  def ago(seconds) = (Time.now - seconds).iso8601(3)

  def anchor(turn_id = v1) = Samagotchi::ReviseAnchor.new(turn_id: turn_id)

  def drop!(entries, revises: anchor, **opts) = described_class.call(entries, turn_id: v3, revises: revises, **opts)

  def at(entries, text) = entries.index { |entry| entry[:content] == text }

  def view(entries, strategy: Samagotchi::LLMContextView::NONE) = Samagotchi::LLMContextView.new(strategy: strategy).messages(entries)

  it "drops only the revised turn's final answer: by chi, noted with the Revise turn's number" do
    entries = kept
    result = drop!(entries)

    edit = Samagotchi::LLMContextEdit.on(entries[at(entries, old_answer)])[Samagotchi::LLMContextEdit::SELF]
    expect(edit).to have_attributes(kind: :drop, by: "chi", note: "revised in turn 3", batch: result.batch_id)
    expect(edit.applied?).to be(true)
    others = entries.each_index.reject { |i| i == at(entries, old_answer) }
    expect(others.select { |i| entries[i].key?(:edits) }).to be_empty
  end

  it "sends the new answer and not the old one; the old turn's opening and steps are still sent" do
    entries = kept
    drop!(entries)
    sent = view(entries)

    expect(sent.to_s).not_to include(old_answer)
    expect(sent.map { |entry| entry[:content] }).to include(new_answer, "Find where the config is parsed.",
                                                            "[execute] config.rb\nengine.rb\nprompt.rb")
    expect(sent.count { |entry| entry[:tool_calls] }).to eq(4)
    expect(sent[at(entries, old_answer)][:content]).to eq("(dropped by chi: revised in turn 3)")

    loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: FakeChatAdapter.new(FakeChatAdapter.text("x")))
    wire = loop_.wire_messages(entries, reasoning: :drop)
    expect(wire.to_s).not_to include(old_answer)
    expect(wire.map { |m| m[:tool_call_id] }.compact).to eq(%w[t1 t2 t3 t4])
    expect(wire).to include(role: "assistant", content: "(dropped by chi: revised in turn 3)")
  end

  it "on api: anthropic sends the old answer as the stub alone, without its saved blocks or thinking" do
    entries = kept(thinking: true)
    drop!(entries)
    adapter = Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false)
    loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter)
    body = adapter.send(:request_body, loop_.wire_messages(entries, reasoning: :all), [], "claude-sonnet-5-5", { max_tokens: 1000 })

    expect(body.to_s).not_to include(old_answer)
    expect(body.to_s).not_to include("sig-ans5")
    expect(body.to_s).to include("(dropped by chi: revised in turn 3)", "sig-t1")
  end

  it "changes nothing without an anchor (no Revise, a canceled or failed one): the view sends the same Array" do
    entries = kept
    before = Marshal.load(Marshal.dump(entries))

    expect(drop!(entries, revises: nil)).to be_nil
    expect(entries).to eq(before)
    expect(view(entries)).to equal(entries)
  end

  it "drops nothing when the Revise turn ends on a step (stopped at its step limit: no finished new version)" do
    entries = kept[0..-2] + [{ role: "model", content: "Let me shorten it.", tool_calls: [{ id: "t9", name: "read", arguments: {} }] },
                             { role: "tool_response", content: "[read] x", tool_call_id: "t9", tool_ids: ["t9"] }]

    expect(drop!(entries)).to be_nil
    expect(entries.none? { |entry| entry.key?(:edits) }).to be(true)
  end

  it "puts the edit on a copy of the answer's entry: an earlier copy of the conversation (a checkpoint) keeps it sent" do
    entries = kept
    checkpoint = entries.dup
    original = entries[at(entries, old_answer)]
    drop!(entries)

    expect(original).not_to have_key(:edits)
    expect(view(checkpoint).to_s).to include(old_answer)
  end

  it "is in the list of edits under the Revise turn, by chi; Restore sends both versions again" do
    entries = kept
    result = drop!(entries)

    list = Samagotchi::LLMContextBatch.list(entries, strategy: Samagotchi::LLMContextView::NONE)
    edit = list.turns.flat_map(&:edits).find { |made| made.id == result.batch_id }
    expect(edit).to have_attributes(by: "chi", who: "chi", kind: "drop", turn: 3, note: "revised in turn 3")
    expect(edit.what).to eq("1 answer")

    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :restore, refs: [result.batch_id])], note: ""
    )
    done = Samagotchi::EditsCommand.apply(entries, request, strategy: Samagotchi::LLMContextView::NONE)
    expect(done.result.restored).to eq([result.batch_id])
    expect(view(entries).map { |entry| entry[:content] }).to include(old_answer, new_answer)
  end

  it "drops the stack's top when the draft was re-targeted (a v3 revising v2, which revised v1)" do
    entries = kept
    drop!(entries, revises: anchor(v1))
    entries += [{ role: "user", content: "cut it", turn_id: "v4-id", revises: { turn_id: v3 } },
                { role: "model", content: "cut." }]
    described_class.call(entries, turn_id: "v4-id", revises: anchor(v3))

    sent = view(entries).map { |entry| entry[:content] }
    expect(sent).to include("(dropped by chi: revised in turn 3)", "(dropped by chi: revised in turn 4)", "cut.")
    expect(sent).not_to include(new_answer, old_answer)
  end

  it "leaves an answer the user dropped already as it is (no second drop over theirs)" do
    entries = kept
    ref = Samagotchi::LLMContextRefs.entry_ref(entries, at(entries, old_answer))
    Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: [ref])], note: "mine"
    ), actor: "user")

    expect(drop!(entries)).to be_nil
    expect(Samagotchi::LLMContextEdit.on(entries[at(entries, old_answer)])[Samagotchi::LLMContextEdit::SELF].by).to eq("user")
  end

  it "keeps an agent's forget of the answer in its was: Restore puts the forget back" do
    entries = kept
    ref = Samagotchi::LLMContextRefs.entry_ref(entries, at(entries, old_answer))
    Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: [ref])], note: "old survey"
    ), actor: "model")
    result = drop!(entries)
    Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :restore, refs: [result.batch_id])], note: ""
    ), actor: "user")

    held = Samagotchi::LLMContextEdit.on(entries[at(entries, old_answer)])[Samagotchi::LLMContextEdit::SELF]
    expect(held).to have_attributes(kind: :forget, by: "model", note: "old survey")
  end

  it "the agent may neither forget nor restore it: the refusal names chi" do
    entries = kept
    result = drop!(entries)
    target = Samagotchi::LLMContextRefs.resolve(entries, Samagotchi::LLMContextRefs.entry_ref(entries, at(entries, old_answer)))

    expect(Samagotchi::LLMContextBatch::Guard.refusal(entries, target)).to eq("dropped by chi")
    batch = Samagotchi::LLMContextRefs.resolve(entries, result.batch_id)
    expect(Samagotchi::LLMContextBatch::Guard.restore_refusal(entries, batch)).to eq("dropped by chi")
  end

  it "puts its cost on the turn's ✂ row at the turn's end and in one log record" do
    entries = kept
    events = []
    allow(Samagotchi::Log).to receive(:info)
    result = drop!(entries, emit: ->(event) { events << event }, model: "m")

    expect(events.size).to eq(1)
    event = events.first
    expect(event).to include(type: :llm_context_edited, moment: "turn_end", batches: [{ id: result.batch_id, kind: "drop", by: "chi" }])
    expect(event[:tail_tokens]).to be_positive
    expect(event[:text]).to match(/\A✂ chi dropped 1 answer · frees ~\d+ tokens\. The next turn reads what comes after the first change again \(about \d+ tokens\)\.\z/)
    expect(Samagotchi::Log).to have_received(:info).with(
      :model, "llm_context_edit",
      hash_including(via: "revise", by: "chi", batch: result.batch_id, what: "1 answer", sent: true, turn_id: v3, revised: v1,
                     model: "m", freed_tokens: be_positive, tail_tokens: be_positive)
    )
  end

  it "never breaks the turn's end: a failure is logged and nothing is returned" do
    allow(Samagotchi::LLMContextBatch).to receive(:call).and_raise(RuntimeError, "boom")
    expect(Samagotchi::Log).to receive(:warn).with(:turn, "revise_drop_failed", hash_including(turn_id: v3, error: "RuntimeError"))

    expect(drop!(kept)).to be_nil
  end
end
