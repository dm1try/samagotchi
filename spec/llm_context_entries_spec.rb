# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_view"
require "samagotchi/llm_context_apply"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_notice"
require "samagotchi/working_set_steer"
require "samagotchi/llm/chat_loop"
require "samagotchi/message_parts"
require_relative "support/test_kernel"
require_relative "support/fake_chat_adapter"
require_relative "support/edit_cases"

# messages-edit P2: edits on any entry, saved through LLMContextBatch and
# sent by the view (design 1): replace, whole-entry stubs, steps, one edit
# per target, the cost, the ✂ row.
RSpec.describe "LLM context edits on any entry" do
  let(:none) { Samagotchi::LLMContextView.new }
  let(:history) { EditCases.base_history }
  let(:chat) { EditCases.chat_entries(history) }
  let(:answer) { chat.index { |entry| entry[:content].to_s.start_with?("Config is parsed") } }
  let(:question) { chat.index { |entry| entry[:content] == "And where is it validated?" } }

  def batch(conversation, kind, refs, note: "n", actor: "user", text: nil, now: "2026-12-15T10:00:00.000Z", **)
    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: Array(refs), text: text)], note: note, **
    )
    Samagotchi::LLMContextBatch.call(conversation, request, actor: actor, now: now)
  end

  def ref(index) = Samagotchi::LLMContextRefs.entry_ref(chat, index)

  describe "a replace" do
    it "sends a user message as its text under its first line, whatever the forget setting" do
      chat[question] = chat[question].merge(images: ["a.png"])
      batch(chat, :replace, ref(question), note: "API key", actor: "plugin:redact", text: "Where is [redacted] validated?")
      sent = none.messages(chat)[question]

      expect(sent[:content]).to eq("(edited by redact: API key)\nWhere is [redacted] validated?")
      expect(sent[:role]).to eq("user")
      expect(sent).not_to have_key(:images)
      expect(chat[question][:content]).to eq("And where is it validated?")
    end

    it "sends a tool result as its text after the output's lead" do
      batch(chat, :replace, "t2", note: "masked", actor: "plugin:redact", text: "def parse(text) ... end")
      expect(none.messages(chat)[5][:content]).to eq("[read] (edited by redact: masked)\ndef parse(text) ... end")
    end

    it "marks a replaced output on the page by who made it and its note, not as a forget" do
      batch(chat, :replace, "t2", note: "masked", actor: "plugin:redact", text: "x")
      expect(Samagotchi::MessageParts.edit_marks(chat)["t2"]).to eq(kind: "replace", by: "plugin:redact", note: "masked")
    end

    it "needs a note, and is refused on a step: the whole step or nothing" do
      expect { batch(chat, :replace, ref(question), note: "", text: "x") }.to raise_error(ArgumentError, /notes required/)
      expect(batch(chat, :replace, "step:t2", text: "x").refused.map(&:why)).to eq(["the whole step or nothing"])
    end
  end

  describe "a whole-entry drop or forget" do
    it "sends a dropped answer as one stub line in its role when the forget setting is off" do
      batch(chat, :drop, ref(answer), note: "old answer", actor: "plugin:loop-guard")
      expect(none.messages(chat)[answer]).to eq(role: "model", content: "(dropped by loop-guard: old answer)",
                                                edits: chat[answer][:edits], edited: true)
    end

    it "names the user who dropped a message, with the note or without" do
      batch(chat, :drop, ref(question), note: "")
      expect(none.messages(chat)[question][:content]).to eq("(dropped by the user)")
    end

    it "sends a forgotten answer only under the forget layer, once applied" do
      batch(chat, :forget, ref(answer), note: "it said lib/config.rb", actor: "model")
      expect(none.messages(chat)).to equal(chat)
      forget = Samagotchi::LLMContextView.new(strategy: [:forget])
      expect(forget.messages(chat)[answer][:content]).to eq(chat[answer][:content])

      outcome = Samagotchi::LLMContextApply.run!(chat, layers: [:forget], rule: :payoff, moment: :turn_end, protect_steps: 0)
      expect(outcome.places.map { |index, edit| [index, edit.id] }).to eq([[answer, "self"]])
      expect(forget.messages(chat)[answer][:content]).to eq("(forgotten) it said lib/config.rb")
    end
  end

  describe "a step" do
    it "is saved as an edit on each result plus a SELF edit on its model entry, one batch; a forget's first keeps its call" do
      result = batch(chat, :forget, %w[step:t3 step:t2], note: "dead end", actor: "model")

      expect(result.stored).to eq(%w[step:t3 step:t2])
      expect(Samagotchi::LLMContextEdit.on(chat[4]).keys).to eq([]) # t2's model entry: the first step
      expect(Samagotchi::LLMContextEdit.on(chat[5]).keys).to eq(["t2"])
      expect(Samagotchi::LLMContextEdit.on(chat[6]).keys).to eq(["self"])
      expect([chat[5], chat[6], chat[7]].map { |e| e[:edits].values.first["batch"] }.uniq).to eq([result.batch_id])
    end

    it "puts two drops side by side on the same result, in the order made" do
      batch(chat, :drop, "step:t3", note: "second", now: "2026-12-15T10:00:00.002Z", actor: "plugin:b")
      batch(chat, :drop, "step:t2", note: "first", now: "2026-12-15T10:00:00.001Z", actor: "plugin:a")

      expect(none.messages(chat)[3][:content]).to eq(
        "[execute] config.rb\nengine.rb\nprompt.rb\n" \
        "(dropped by a: first · 1 step after this result left out)\n(dropped by b: second · 1 step after this result left out)"
      )
    end

    it "is restored whole by its batch id" do
      result = batch(chat, :drop, %w[step:t2 step:t3], actor: "plugin:loop-guard")
      restore = batch(chat, :restore, result.batch_id, note: "")

      expect(restore.restored).to eq([result.batch_id])
      expect(chat.none? { |entry| entry[:edits] }).to be(true)
    end

    it "is weighed from the result its note line rides on" do
      result = batch(chat, :drop, "step:t2", actor: "plugin:loop-guard", dry_run: true)
      freed, tail = Samagotchi::LLMContextApply.weigh(chat, layers: [], edits: result.places)
      trial = Marshal.load(Marshal.dump(chat))
      batch(trial, :drop, "step:t2", actor: "plugin:loop-guard")
      after = none.messages(trial)

      expect(tail).to eq(Samagotchi::LLMContextView.chars(after[3..]))
      expect(freed).to eq(Samagotchi::LLMContextView.chars(chat) - Samagotchi::LLMContextView.chars(after))
      expect(chat.none? { |entry| entry[:edits] }).to be(true)
    end
  end

  describe "one edit per target" do
    it "keeps the older edit in was; a restore puts it back" do
      batch(chat, :replace, "t2", note: "masked", actor: "plugin:redact", text: "x")
      batch(chat, :drop, "t2", note: "", actor: "user")
      expect(Samagotchi::LLMContextEdit.on(chat[5])["t2"].was).to include("kind" => "replace", "text" => "x")

      batch(chat, :restore, "t2", note: "")
      expect(Samagotchi::LLMContextEdit.on(chat[5])["t2"]).to have_attributes(kind: :replace, text: "x")
    end
  end

  describe "the words that read who made a drop" do
    it "names a plugin's drop by its plugin, the user's as before" do
      expect(Samagotchi::WorkingSetSteer::Refused.text(:dropped, by: "plugin:loop-guard")).to eq("dropped by loop-guard")
      expect(Samagotchi::WorkingSetSteer::Refused.text(:dropped, by: "user")).to eq("dropped by the user")
      expect(Samagotchi::WorkingSetSteer::Refused.new(:undrop_first, by: "plugin:x").message).to eq("dropped by x: undrop it first")
    end
  end

  describe "the ✂ row" do
    it "groups a plugin's dropped steps and names who dropped them, each step by its first call; a batch made in a turn emits it" do
      rows = []
      request = Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: %w[step:t2 step:t3])], note: "repeated call"
      )
      result = Samagotchi::LLMContextBatch.call(chat, request, actor: "plugin:loop-guard", emit: rows.method(:<<))

      expect(rows.size).to eq(1)
      expect(rows.first[:text]).to eq("✂ loop-guard dropped 2 steps · frees nothing")
      expect(rows.first[:groups]).to eq([{ kind: "drop", note: "repeated call", by: "plugin:loop-guard",
                                           items: [{ kind: "step", ref: "step:t2", tool: "read", title: "lib/config.rb", ids: ["t2"] },
                                                   { kind: "step", ref: "step:t3", tool: "execute",
                                                     title: "grep -n parse lib/engine.rb", ids: ["t3"] }] }])
      expect(rows.first[:batches]).to eq([{ id: result.batch_id, kind: "drop", by: "plugin:loop-guard" }])
    end

    # messages-edit P4c: the page finds every row of a dropped step by these ids, not only its first call's.
    it "lists a step of two calls by its first call, with both results' ids" do
      two = EditCases.chat_entries(EditCases.batch_history)
      rows = []
      request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: %w[step:t2])], note: "dup reads")
      Samagotchi::LLMContextBatch.call(two, request, actor: "user", emit: rows.method(:<<))

      expect(rows.first[:groups].first[:items]).to eq([{ kind: "step", ref: "step:t2", tool: "read", title: "a", ids: %w[t2 t3] }])
    end

    it "counts a forget's steps and answers beside its outputs" do
      batch(chat, :forget, %w[step:t1 step:t2], note: "dead end", actor: "model")
      batch(chat, :forget, ref(answer), note: "dead end", actor: "model")
      outcome = Samagotchi::LLMContextApply.run!(chat, layers: [:forget], rule: :payoff, moment: :turn_end, protect_steps: 0)
      event = Samagotchi::LLMContextNotice.event(chat, outcome, moment: :turn_end)

      expect(event[:text]).to start_with("✂ forgot 2 steps, 1 answer · ")
      expect(event[:batches].size).to eq(2)
    end
  end

  describe "the working set" do
    it "counts a left-out step's read as sending nothing" do
      Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["step:t2"])], note: "dup"
      ), actor: "plugin:loop-guard")
      item = Samagotchi::WorkingSet.build(chat, cwd: "/repo", strategy: :none, stat: ->(_) { raise Errno::ENOENT })
                                   .items.find { |entry| entry.key == "/repo/lib/config.rb" }

      expect(item.tokens).to eq(0)
      expect(item.state).to eq(Samagotchi::WorkingSet::DROPPED)
    end
  end

  describe "the stored edits on any entry" do
    it "ride through the chat loop's saved shape and the native loop's copy" do
      batch(chat, :drop, ref(question), note: "k")
      batch(chat, :drop, ref(answer), note: "k")
      plain = Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: FakeChatAdapter.new).plain(chat)
      native = test_kernel.send(:sanitize_history, chat)

      [plain, native].each do |copy|
        expect(copy[question][:edits]).to eq(chat[question][:edits])
        expect(copy[answer][:edits]).to eq(chat[answer][:edits])
      end
    end
  end
end
