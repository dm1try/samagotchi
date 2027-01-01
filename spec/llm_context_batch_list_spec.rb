# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_batch"
require "samagotchi/edits_command"
require_relative "support/edit_cases"

# The list of edits (LLMContextBatch.list, messages-edit design 8) and the
# user's rules of EditsCommand.apply: what is counted, under which turn,
# in which order, chi's stubs, the waiting ones; a restore takes a whole
# edit and never chi's stub; a dry run stores nothing.
RSpec.describe Samagotchi::LLMContextBatch::List do
  let(:chat) do
    EditCases.chat_entries(EditCases.base_history).tap do |entries|
      entries[1][:at] = "2026-12-15T11:00:00.000+01:00"
      entries[9][:at] = "2026-12-15T11:30:00.000+01:00"
    end
  end
  let(:answer) { 8 }

  def batch(kind, refs, actor:, at:, note: "n", text: nil)
    op = Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: Array(refs), text: text)
    Samagotchi::LLMContextBatch.call(chat, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: note), actor: actor, now: at)
  end

  def legacy(index, id, kind:, at:, note: "old", by: "user", applied: true)
    edit = Samagotchi::LLMContextEdit.new(id: id, kind: kind, note: note, by: by, staged_at: at, applied_at: applied ? at : nil)
    Samagotchi::LLMContextEdit.store(chat[index], edit)
  end

  def list(strategy = Samagotchi::LLMContextView::NONE) = Samagotchi::LLMContextBatch.list(chat, strategy: strategy)

  it "is empty with no edits, and says what the model gets of the whole" do
    result = list
    expect(result).to have_attributes(count: 0, turns: [], waiting: [], empty?: true)
    expect(result.sent).to eq(result.whole)
    expect(result.to_h).to include(v: 1, strategy: "none", count: 0, stubs: { count: 0, freed_tokens: 0 })
  end

  it "says what each restore costs at a price, and nothing without one or at a free model's" do
    batch(:drop, "step:t2", actor: "user", at: "2026-12-15T10:10:00.000Z")
    paid = Samagotchi::ModelPrice.new(input: 3_000_000.0, cache_read: 0.0, cache_write: 0.0, output: 0.0)
    free = Samagotchi::ModelPrice.new(input: 0.0, cache_read: 0.0, cache_write: 0.0, output: 1.0)
    edit = ->(price) { list.to_h(price: price)[:turns].first[:edits].first }

    tail = edit.call(nil)[:restore_tail_tokens]
    expect(edit.call(paid)[:restore_cost]).to eq(format("≈$%.2f", tail * 3.0))
    expect(edit.call(nil)).not_to have_key(:restore_cost)
    expect(edit.call(free)).not_to have_key(:restore_cost)
  end

  it "lists each edit under the turn it was made in, by time (an edit between turns under the turn before)" do
    drop = batch(:drop, "step:t2", actor: "plugin:loop-guard", at: "2026-12-15T10:10:00.000Z")
    # Between turn 1's end and turn 2's start (11:20 local): turn 1's.
    between = batch(:drop, Samagotchi::LLMContextRefs.entry_ref(chat, answer), actor: "user", at: "2026-12-15T10:20:00.000Z")
    late = batch(:drop, "t4", actor: "user", at: "2026-12-15T10:45:00.000Z")

    result = list

    expect(result.turns.map(&:number)).to eq([2, 1])
    expect(result.turns.map { |turn| turn.edits.map(&:id) }).to eq([[late.batch_id], [drop.batch_id, between.batch_id]])
    expect(result.edits.map(&:order)).to eq([3, 1, 2])
    expect(result.turns.last.at).to eq("2026-12-15T11:00:00.000+01:00")
    expect(result.find(drop.batch_id)).to have_attributes(who: "loop-guard", what: "1 step", kind: "drop", note: "n")
    expect(result.find(between.batch_id).what).to eq("1 answer")
    expect(result.turns.last.makers).to eq("loop-guard" => 1, "the user" => 1)
  end

  # /edits shows the newest turn's edits, then at most TURNS_SHOWN turns in
  # all, one line each, two to a line; the rest is one "… N older turns".
  it "shows at most 12 turns in /edits, the rest as one older line" do
    history = (1..15).flat_map do |n|
      [[:user, "q#{n}"], [:step, "t#{n}", "execute", { "command" => "ls #{n}" }, "out #{n}", ""], [:answer, "a#{n}"]]
    end
    many = EditCases.chat_entries([[:system, "s"], *history])
    many.each { |entry| entry.delete(:at) }
    (1..15).each do |n|
      op = Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t#{n}"])
      Samagotchi::LLMContextBatch.call(many, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "n#{n}"), actor: "user",
                                                                                                        now: format("2026-12-15T09:%02d:00.000Z", n))
    end

    text = Samagotchi::EditsCommand.text(Samagotchi::LLMContextBatch.list(many, strategy: Samagotchi::LLMContextView::NONE))
    lines = text.lines.map(&:chomp)

    expect(lines[1]).to start_with("turn 15 · 1 edit · ~")
    expect(lines[2]).to match(/\A  b\h{4}  the user     1 output/)
    expect(lines[3]).to eq('        "n15"')
    shown = lines.grep(/turn \d+ · /).flat_map { |line| line.scan(/turn (\d+) · /).flatten.map(&:to_i) }
    expect(shown).to eq((4..15).to_a.reverse)
    expect(lines.grep(/\Aturn 14 · .*turn 13 · /).size).to eq(1)
    expect(lines).to include("… 3 older turns with edits: /edits turn N lists one")
    expect(text).not_to include("turn 3 ·")
  end

  it "lists by position in a session whose openings carry no time" do
    chat.each { |entry| entry.delete(:at) }
    batch(:drop, "t4", actor: "user", at: "2026-12-15T09:00:00.000Z")
    expect(list.turns.map(&:number)).to eq([2])
  end

  it "counts what each edit frees from one pass over the view, and a restore's tail from its first entry" do
    chat[5][:content] = "[read] #{"x" * 800}"
    made = batch(:drop, "t2", actor: "user", at: "2026-12-15T10:10:00.000Z")
    result = list
    edit = result.find(made.batch_id)
    own = Samagotchi::LLMContextView.chars([chat[5]])
    sent = Samagotchi::LLMContextView.chars([Samagotchi::LLMContextView.new.messages(chat)[5]])

    expect(edit.freed).to eq(own - sent).and be > 700
    expect(result.freed).to eq(edit.freed)
    expect(result.whole - result.sent).to eq(edit.freed)
    tail = Samagotchi::LLMContextView.chars(Samagotchi::LLMContextView.new.messages(chat)[5..])
    expect(edit.restore_tail).to eq(tail + edit.freed)
  end

  it "gives chi's stubs one count, the waiting forgets their own line, and leaves out edits not sent under the setting" do
    legacy(3, "t1", kind: :stale, by: "chi", at: "2026-12-15T10:05:00.000Z")
    forget = batch(:forget, "t3", actor: "model", at: "2026-12-15T10:06:00.000Z")

    under_none = list
    expect(under_none.stubs.number).to eq(0)
    expect(under_none.waiting).to eq([])

    result = list(%i[stale forget])
    expect(result.stubs.number).to eq(1)
    expect(result.count).to eq(0)
    expect(result.waiting.map(&:id)).to eq([forget.batch_id])
    expect(result.waiting.first).to have_attributes(who: "the agent", order: nil, waiting: true)
  end

  it "groups an edit saved before batches by its call (kind, note, author, time), named by its first output" do
    legacy(3, "t1", kind: :drop, at: "2026-12-15T10:05:00.000Z")
    legacy(5, "t2", kind: :drop, at: "2026-12-15T10:05:00.000Z")
    legacy(7, "t3", kind: :drop, at: "2026-12-15T10:07:00.000Z")

    expect(list.edits.map { |edit| [edit.id, edit.what] }).to eq([["t1", "2 outputs"], ["t3", "1 output"]])
  end

  describe "the user's rules (EditsCommand.apply)" do
    def apply(ops, note: "", dry_run: false)
      request = Samagotchi::LLMContextBatch::Request.new(ops: ops, note: note, dry_run: dry_run)
      Samagotchi::EditsCommand.apply(chat, request, strategy: Samagotchi::LLMContextView::NONE)
    end

    def op(kind, refs) = Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: refs)

    it "restores an older edit's whole group from one of its outputs" do
      legacy(3, "t1", kind: :drop, at: "2026-12-15T10:05:00.000Z")
      legacy(5, "t2", kind: :drop, at: "2026-12-15T10:05:00.000Z")

      done = apply([op(:restore, ["t2"])])

      expect(done.result.restored).to contain_exactly("t1", "t2")
      expect(chat.none? { |entry| entry[:edits] }).to be(true)
    end

    it "refuses a restore of chi's stub: a newer copy is sent" do
      legacy(3, "t1", kind: :stale, by: "chi", at: "2026-12-15T10:05:00.000Z")

      done = apply([op(:restore, ["t1"])])

      expect(done.result).to be_nil
      expect(done.refused).to eq([["t1", Samagotchi::LLMContextBatch::Refused.text(:stale)]])
    end

    it "weighs a dry run as the change would be, storing nothing" do
      before = Marshal.load(Marshal.dump(chat))

      done = apply([op(:drop, ["step:t2"])], dry_run: true)
      answer = Samagotchi::EditsCommand.dry_answer(done)

      expect(chat).to eq(before)
      expect(answer).to include(dry_run: true, stored: ["step:t2"], refused: [], what: "1 step")
      expect(answer[:freed_tokens]).to be_positive
      expect(answer[:cost]).to start_with("Frees about ").and include("The next turn reads")
    end

    it "weighs a dry restore on a copy: its tail, the conversation as it was" do
      made = batch(:drop, "t2", actor: "user", at: "2026-12-15T10:10:00.000Z")
      before = Marshal.load(Marshal.dump(chat))

      answer = Samagotchi::EditsCommand.dry_answer(apply([op(:restore, [made.batch_id])], dry_run: true))

      expect(chat).to eq(before)
      expect(answer).to include(restored: [made.batch_id], restores: "1 output")
      expect(answer[:restore_tail_tokens]).to be_positive
      expect(answer[:cost]).to start_with("The next turn reads")
    end
  end

  it "lists chi's cut as one edit of chi's, under none too" do
    EditCases.cut!(chat, "t1" => "(cut)", "t2" => "(cut)")

    made = list.edits
    expect(made.size).to eq(1)
    expect(made.first).to have_attributes(kind: "cut", who: "chi", what: "2 outputs", note: "")
    expect(made.first.freed).to be_positive
    expect(list.stubs.number).to eq(0)
  end
end
