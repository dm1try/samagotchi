# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/away/rows"

# Which sessions the "while you were away" list shows, and as what
# (Web::Away::Rows): pure, over SessionHub#entries' pairs.
RSpec.describe Samagotchi::Web::Away::Rows do
  let(:left) { Time.utc(2026, 12, 22, 12, 0, 0) }
  let(:now) { left + 7200 }
  let(:pairs) { [] }

  def at(minutes) = (left + (minutes * 60)).iso8601(3)

  # One session as the hub holds it: its summary, and of the Session only
  # what a summary leaves out. Minutes count from when the owner left.
  def add(id, ended: nil, outcome: "completed", text: "It works.", asked: nil, driver: nil, first: nil, status: "idle", **summary)
    turn = ended && { "outcome" => outcome, "ended_at" => at(ended), **(summary.delete(:turn) || {}) }
    now_line = { phase: { "completed" => "done" }.fetch(outcome, outcome), text: text, at: at(ended) } if ended
    question = asked && { id: "q-#{id}", kind: "question", created_at: at(asked) }
    now_line = { phase: "waiting", text: "Which one?", kind: "question", at: at(asked) } if asked
    now_line = { phase: "running", text: "running specs", tool: "execute", at: at(110) } if status == "running" && !asked
    pairs << [{ id: id, title: "T #{id}", status: status, created_at: at(-600), last_turn: turn, pending_question: question,
                now: now_line, project_root: "/work/shop", **summary },
              Struct.new(:id, :driver, :first_turn_client_id).new(id, driver, first)]
    id
  end

  def index = described_class::Index.new(pairs)

  def build(last: nil, kept: [], alone: false) = described_class.build(index, since: left, last: last, kept: kept, alone: alone)

  def rows(**) = build(**)&.rows

  def show(id, group) = described_class.show(index, id, group, now: now)

  describe "the groups" do
    it "puts each session in the first group that fits: need, middle, finished, running" do
      add("run", status: "running")
      add("done", ended: 30)
      add("mine", ended: 20)
      add("ask", ended: 10, asked: 40)

      expect(rows(last: "mine")).to eq([%w[ask need], %w[mine middle], %w[done finished], %w[run running]])
      expect(rows(last: "ask")).to eq([%w[ask need], %w[done finished], %w[mine finished], %w[run running]])
    end

    it "lists all that need the owner, the longest wait first, a card (no time) last" do
      add("new", asked: 90)
      add("card", pending_card: { id: "k", bundle: "check-in" })
      add("old", asked: -300)
      expect(rows).to eq([%w[old need], %w[new need], %w[card need]])
    end

    it "lists what ended since the owner left, newest first: completed, failed, stopped by a hook; not the owner's own Stop" do
      add("before", ended: -1)
      add("early", ended: 5)
      add("failed", ended: 50, outcome: "failed")
      add("hook", ended: 60, outcome: "canceled", turn: { "stopped_by" => "loop-guard" })
      add("stopped", ended: 70, outcome: "canceled")
      add("limit", ended: 80, outcome: "not_continued")
      expect(rows).to eq([%w[hook finished], %w[failed finished], %w[early finished]])
    end

    it "keeps at most 50 finished ones and counts the rest" do
      55.times { |i| add("s#{i}", ended: i + 1) }
      built = build
      expect([built.rows.size, built.rows.first, built.rows.last, built.more]).to eq([50, %w[s54 finished], %w[s5 finished], 5])
    end
  end

  describe "which sessions" do
    it "takes a delegate only when it needs the owner and its parent doesn't have the question" do
      add("parent", ended: -30)
      add("child", parent_id: "parent", delegate: true, asked: 10)
      add("relayed", parent_id: "parent", delegate: true, pending_question: { id: "q", kind: "approval", relayed_to: "parent" })
      add("reported", parent_id: "parent", delegate: true, ended: 20)
      add("working", parent_id: "parent", delegate: true, status: "running")
      add("fork", parent_id: "parent", delegate: false, ended: 15)

      expect(rows).to eq([%w[child need], %w[fork finished]])
      expect(show("child", "need")).to include(parent: "T parent")
      expect(rows(last: "reported")).to eq([%w[child need], %w[fork finished]])
    end

    it "takes one a schedule or an agent started only when it needs the owner or failed, or was the last touched" do
      [{ driver: "agent:claude" }, { first: "system:schedule:abc" }].each_with_index do |by, i|
        add("ok#{i}", ended: 10, **by)
        add("bad#{i}", ended: 20 + i, outcome: "failed", **by)
        add("ask#{i}", asked: 30 + i, **by)
        add("run#{i}", status: "running", **by)
      end
      expect(rows).to eq([%w[ask0 need], %w[ask1 need], %w[bad1 finished], %w[bad0 finished]])
      expect(rows(last: "ok1")).to include(%w[ok1 middle])
    end

    it "takes the owner's own session a schedule ran in, one row (its last turn's origin doesn't matter)" do
      add("mine", ended: 40, turn: { "origin" => "schedule" })
      expect(rows).to eq([%w[mine finished]])
    end

    it "leaves out archived, test run and broken ones" do
      add("archived", asked: 1, archived: true)
      add("test", asked: 1, test_run: true)
      add("broken", asked: 1, damaged: "bad JSON")
      expect(rows).to be_nil
      expect(rows(last: "archived", alone: true)).to be_nil
    end
  end

  describe "when there is a list at all" do
    it "is none for running ones alone, nor for the last touched one alone" do
      add("run", status: "running")
      add("mine", ended: -5)
      expect(rows(last: "mine")).to be_nil
    end

    it "comes with the last touched one alone when the caller says so (3 hours, unsent text), or when it finished meanwhile" do
      add("run", status: "running")
      add("mine", ended: -5)
      add("after", ended: 5)
      expect(rows(last: "mine", alone: true)).to eq([%w[mine middle], %w[after finished], %w[run running]])
      pairs.pop
      expect(rows(last: "mine", alone: true)).to eq([%w[mine middle], %w[run running]])
      expect(rows(alone: true)).to be_nil
      pairs.clear
      add("mine", ended: 5)
      expect(rows(last: "mine")).to eq([%w[mine middle]])
    end
  end

  describe "rows kept from the list before" do
    it "joins finished ones never opened, by their own time; one that waits, or was the last touched, has its first group" do
      add("old", ended: -90)
      add("asks", ended: -80, asked: 5)
      add("last", ended: -70)
      add("new", ended: 5)
      expect(rows(kept: %w[old asks last new], last: "last"))
        .to eq([%w[asks need], %w[last middle], %w[new finished], %w[old finished]])
    end
  end

  describe "a session continued, archived or deleted" do
    it "names a continued one's newest link, and none for one archived or gone with no link" do
      add("a", archived: true)
      add("b", archived: true, continues: "a")
      add("c", ended: 5, continues: "b")
      add("d", ended: 5, continues: "gone")
      add("e", ended: 5, archived: true)
      expect(%w[a b c gone e nobody].map { |id| index.head(id) }).to eq(["c", "c", "c", "d", nil, nil])
      expect(rows(last: "a")).to include(%w[c middle])
      expect(rows(kept: %w[a e nobody])).to eq([%w[c finished], %w[d finished]])
    end

    it "gives a session on the list its own row, though another continues it" do
      add("back", asked: 5) # unarchived after its continue
      add("next", ended: -5, continues: "back")
      add("done", ended: 5)
      add("dropped", ended: -5, continues: "done", archived: true)
      expect(%w[back next done dropped].map { |id| index.head(id) }).to eq(["back", "next", "done", nil])
      expect(rows(last: "done")).to eq([%w[back need], %w[done middle]])
    end
  end

  describe ".still?" do
    it "drops a needs-you row once nothing waits, and no other" do
      add("ask", asked: 5)
      add("done", ended: 5)
      stays = ->(id, group) { described_class.still?(group, index.summary(id)) }
      expect([stays.call("ask", "need"), stays.call("done", "need"), stays.call("done", "finished"), stays.call("done", "running")])
        .to eq([true, false, true, true])
    end
  end

  describe ".show" do
    it "says a question, its kind and how long it waits; a card has neither words nor an age" do
      add("ask", asked: 60, auto_title: "x")
      add("card", pending_card: { id: "k", bundle: "check-in" })
      expect(show("ask", "need")).to eq(
        id: "ask", group: "need", name: "T ask", parent: nil, project: "shop", dir: "/work/shop",
        url: "/?dir=/work/shop#/s/ask?from=away", state: "waiting", kind: "question", text: "Which one?", age_s: 3600
      )
      expect(show("card", "need")).to include(state: "waiting", kind: "card", text: nil, age_s: nil)
    end

    it "says how a turn ended: the answer's first sentence, the error, the hook; no sentence is no text" do
      add("done", ended: 60)
      add("bare", ended: 60, now: nil)
      add("failed", ended: 90, outcome: "failed", turn: { "error_kind" => "rate_limit" })
      add("hook", ended: 90, outcome: "canceled", turn: { "stopped_by" => "loop-guard" })
      expect(show("done", "finished")).to include(state: "finished", kind: nil, text: "It works.", age_s: 3600)
      expect(show("bare", "finished")).to include(state: "finished", text: nil)
      expect(show("failed", "finished")).to include(state: "failed", text: "rate limit", age_s: 1800)
      expect(show("failed", "finished")[:url]).to end_with("failed?from=away")
      expect(show("hook", "finished")).to include(state: "stopped", text: "loop-guard")
    end

    it "says the running step, and how a running one that ended did" do
      add("run", status: "running")
      expect(show("run", "running")).to include(state: "running", text: "running specs", age_s: 600)
      pairs.clear
      add("run", ended: 115)
      expect(show("run", "running")).to include(group: "running", state: "finished", text: "It works.", age_s: 300)
    end

    it "keeps a finished row's ending while its session runs again, without the step's words" do
      add("again", ended: 60, status: "running")
      expect(show("again", "finished")).to include(state: "finished", text: nil, age_s: 3600)
      expect(show("again", "middle")).to include(state: "running", text: "running specs")
    end

    it "is idle for one no turn of which ended, names its folder without a project, and never has a negative age" do
      add("new", project_root: nil, working_directory: "/tmp/notes")
      expect(show("new", "middle")).to include(state: "idle", text: nil, age_s: nil, project: "notes", dir: nil,
                                               url: "/?scope=all#/s/new?from=away")
      add("ahead", ended: 500)
      expect(show("ahead", "finished")).to include(age_s: 0)
    end
  end
end
