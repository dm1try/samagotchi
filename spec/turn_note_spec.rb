# frozen_string_literal: true

require "spec_helper"
require "samagotchi/cut"
require "samagotchi/session_messages"
require "samagotchi/turn_note"

RSpec.describe Samagotchi::TurnNote do
  it "is a tail system message with its own kind" do
    note = described_class.empty
    expect(note).to include(role: "system", kind: "turn_note")
    expect(note[:content]).to start_with("[SYSTEM: ").and end_with("]")
    expect(described_class.note?(note)).to be(true)
    expect(described_class.note?({ role: "system", kind: "turn_note" })).to be(true)
    expect(described_class.note?({ role: "system", content: "x" })).to be(false)
    expect(described_class.note?(nil)).to be(false)
  end

  describe ".empty" do
    it "carries a marker the UIs draw the notice from: the retries, and the empty steps when any" do
      steps = [{ role: "model", content: "<think>a</think>" }]
      expect(described_class.empty).to include(kind: "turn_note", empty_answer: { retries: 0 })
      expect(described_class.empty(retries: 2, steps: steps)).to include(empty_answer: { retries: 2, steps: steps })
      expect(described_class.empty(retries: 1)[:content]).to eq(described_class.empty[:content])
    end

    it "keeps only the tail of a long step's thinking, marking the cut and keeping the opening tag" do
      limit = described_class::STEP_CHARS
      long = ("a" * 5) + ("b" * limit)
      steps = [{ role: "model", content: "<think>#{long}", thinking: long },
               { role: "model", content: "short", thinking: nil }]
      kept = described_class.empty(steps: steps)[:empty_answer][:steps]
      expect(kept[0][:thinking]).to eq("[… 5 earlier characters cut]\n#{"b" * limit}")
      expect(kept[0][:content]).to eq("<think>[… 12 earlier characters cut]\n#{"b" * limit}")
      expect(kept[1]).to eq(role: "model", content: "short", thinking: nil)

      gemma = "<|channel>thought#{"c" * limit}<channel|>"
      expect(described_class.empty(steps: [{ role: "model", content: gemma }])[:empty_answer][:steps][0][:content])
        .to start_with("<|channel>thought[… ").and end_with("c<channel|>")
    end

    it "finds the marker, a reloaded one too, and nil on other messages" do
      expect(described_class.empty_answer(described_class.empty(retries: 1))).to eq({ retries: 1 })
      expect(described_class.empty_answer(Samagotchi::SessionMessages.symbolize({ "role" => "system", "kind" => "turn_note", "empty_answer" => { "retries" => 2 } })))
        .to eq({ retries: 2 })
      expect(described_class.empty_answer(described_class.failed("x"))).to be_nil
      expect(described_class.empty_answer(nil)).to be_nil
    end

    it "says a refused turn was refused, with the refusal on its marker" do
      note = described_class.empty(refusal: { category: "cyber" })

      expect(note[:empty_answer]).to eq(retries: 0, refusal: { category: "cyber" })
      expect(note[:content]).to include("refused by the provider (cyber)", "The user's last message is still unanswered.")
      expect(described_class.empty(refusal: {})[:content]).to include("refused by the provider.")
    end

    it "words a refusal's notice with its category when it has one" do
      expect(described_class.empty_answer_line(0, refusal: { category: "cyber" })).to eq("no answer: refused by the provider (cyber)")
      expect(described_class.empty_answer_line(0, refusal: { category: "bio" })).to eq("no answer: refused by the provider (bio)")
      expect(described_class.empty_answer_line(0, refusal: {})).to eq("no answer: refused by the provider")
    end

    it "words the notice the UIs show, with the retries when there were any" do
      expect(described_class.empty_answer_line(0)).to eq("no answer: the model returned nothing")
      expect(described_class.empty_answer_line(1)).to eq("no answer: the model returned nothing (after 1 retry)")
      expect(described_class.empty_answer_line("2")).to eq("no answer: the model returned nothing (after 2 retries)")
    end
  end

  it "names the failure on one line and says the message went unanswered" do
    note = described_class.failed("network error after 2 attempts\n(host main: ECONNREFUSED)")
    expect(note[:content]).to eq("[SYSTEM: the previous turn failed before any answer: network error after 2 attempts (host main: ECONNREFUSED). The user's last message was not answered.]")
  end

  it "says a failed wake turn left the wake unanswered, not a message of the user's" do
    note = described_class.failed("HTTP 500", continued: true, wake: "the change in attached context\npr-7")
    expect(note[:content]).to eq("[SYSTEM: the previous turn failed before any answer: HTTP 500. The wake turn for the change in " \
                                 "attached context pr-7 was not answered; chi starts no other wake turn until the user writes.]")
    expect(note[:content]).not_to include("user's last message")
  end

  it "says what becomes of a failed wake turn's news when the caller keeps it" do
    note = described_class.failed("HTTP 500", continued: true, wake: "a delegate's report",
                                              kept: "chi keeps the report and brings it again with the user's next message.")
    expect(note[:content]).to end_with("chi starts no other wake turn until the user writes. " \
                                       "chi keeps the report and brings it again with the user's next message.]")
  end

  it "says a failed turn's work stays, with the tool steps it got to" do
    note = described_class.failed("out of credits\non host or", steps: 3)
    expect(note[:content]).to eq("[SYSTEM: the previous turn failed after 3 tool steps: out of credits on host or. " \
                                 "Its work so far (tool calls, file changes) stays; the user's last message is not answered yet.]")
    expect(described_class.failed("HTTP 500", steps: 1)[:content]).to include("failed after 1 tool step: HTTP 500.")
    expect(described_class.failed("HTTP 500", steps: 2, continued: true)[:content]).to end_with("stays; the continued turn stopped there.]")
    expect(described_class.failed("HTTP 500", steps: 2, continued: true, wake: "a delegate's report")[:content])
      .to end_with("stays; the wake turn for a delegate's report stopped there; chi starts no other wake turn until the user writes.]")
  end

  it "says a rolled-back turn's steps and effects without marking the steps kept" do
    note = described_class.failed("HTTP 500", restored: true, steps: 2, files: %w[b a], tasks: %w[t1],
                                  running_tasks: [{ id: "t1", command: "sleep 10" }])
    expect(note[:content]).to start_with("[SYSTEM: the previous turn failed after 2 tool steps: HTTP 500. " \
                                         "Those steps were taken out of the conversation, but what they did stays.")
    expect(note[:content]).to include("Files written or edited: b, a.", "Still running: task t1 (sleep 10).",
                                      "Shell commands may have changed more: check the files before you do the work again.",
                                      "The message went back to the user, who may send it again.")
    expect(note).to include(restored: true)
    expect(note).not_to have_key(:kept)
    expect(note[:lost]).to eq(steps: 2, files: %w[b a], tasks: %w[t1])
  end

  it "carries lost facts when a second failure replaces a rolled-back note" do
    old = described_class.failed("overflow", restored: true, steps: 2, files: %w[a], tasks: %w[t1],
                                 running_tasks: [{ id: "t1", command: "sleep 10" }])
    new = described_class.failed("connection refused", restored: true)
    note = described_class.replace_trailing([old], new).last

    expect(note[:content]).to include("before any answer: connection refused",
                                      "An earlier failed turn was taken out of the conversation too, but what it did stays.",
                                      "Files written or edited: a.", "Tasks it started: t1 (see task_list).")
    expect(note[:content]).not_to include("Still running:")
    expect(note[:lost]).to eq(steps: 2, files: %w[a], tasks: %w[t1])
  end

  it "joins new and old lost files and tasks with the new turn first" do
    old = described_class.failed("first overflow", restored: true, steps: 2, files: %w[a], tasks: %w[t1],
                                 running_tasks: [{ id: "t1", command: "sleep 10" }])
    new = described_class.failed("second overflow", restored: true, steps: 1, files: %w[b], tasks: %w[t2],
                                 running_tasks: [{ id: "t2", command: "sleep 2" }])
    note = described_class.replace_trailing([old], new).last

    expect(note[:content]).to include("Files written or edited: b.",
                                      "An earlier failed turn was taken out of the conversation too, but what it did stays.",
                                      "Files written or edited: a.", "Tasks it started: t1 (see task_list).")
    expect(note[:content]).not_to include("Still running: task t1")
    expect(note[:lost]).to eq(steps: 1, files: %w[b a], tasks: %w[t2 t1])
  end

  it "deduplicates carried tasks with the new turn first" do
    old = described_class.failed("old", restored: true, steps: 1, tasks: %w[t1 t2])
    new = described_class.failed("new", restored: true, steps: 1, tasks: %w[t3 t2])
    note = described_class.replace_trailing([old], new).last

    expect(note[:lost][:tasks]).to eq(%w[t3 t2 t1])
  end

  it "carries all earlier facts in one sentence on a third failure" do
    first = described_class.failed("first", restored: true, steps: 1, files: %w[a], tasks: %w[t1])
    second = described_class.replace_trailing([first],
                                              described_class.failed("second", restored: true, steps: 1, files: %w[b], tasks: %w[t2])).last
    third = described_class.replace_trailing([second],
                                             described_class.failed("third", restored: true, steps: 1, files: %w[c], tasks: %w[t3])).last

    expect(third[:content].scan("An earlier failed turn").size).to eq(1)
    expect(third[:content]).to include("Files written or edited: c.", "Files written or edited: b, a.",
                                       "Tasks it started: t2, t1 (see task_list).")
    expect(third[:lost]).to eq(steps: 1, files: %w[c b a], tasks: %w[t3 t2 t1])
    expect(described_class.failure_summary([third])).to eq("third")
    expect(described_class.restored_failure([third])).to eq("third")
    expect(described_class.failure_summary([third.merge(content: "[SYSTEM: reworded]")])).to eq("third")
    expect(described_class.restored_failure([third.merge(content: "[SYSTEM: reworded]")])).to eq("third")
  end

  it "caps the earlier sentence's files and task ids" do
    files = (1..23).map { |n| "f#{n}" }
    tasks = (1..7).map { |n| "t#{n}" }
    old = described_class.failed("old", restored: true, steps: 1, files: files, tasks: tasks)
    new = described_class.failed("new", restored: true)
    note = described_class.replace_trailing([old], new).last

    expect(note[:content]).to include("Files written or edited: #{(1..20).map { |n| "f#{n}" }.join(", ")} and 3 more.",
                                      "Tasks it started: t1, t2, t3, t4, t5 and 2 more (see task_list).")
    expect(note[:content]).to start_with(new[:content].delete_suffix("]"))
  end

  it "does not carry facts across a successful turn between failures" do
    old = described_class.failed("overflow", restored: true, steps: 2, files: %w[a])
    good = { role: "assistant", content: "done" }
    new = described_class.failed("connection refused", restored: true)
    messages = described_class.replace_trailing([old, good], new)

    expect(messages.first).to eq(old)
    expect(messages.last[:content]).not_to include("Files written or edited")
    expect(messages.last).not_to have_key(:lost)
  end

  it "lists at most twenty files in the sentence and stores at most two hundred" do
    files = (1..22).map { |n| "f#{n}" }
    expect(described_class.file_list(files)).to eq("#{(1..20).map { |n| "f#{n}" }.join(", ")} and 2 more")
    note = described_class.failed("HTTP 500", restored: true, steps: 1, files: (1..205).map { |n| "f#{n}" })
    expect(note[:content]).to include("and 185 more.")
    expect(note[:lost][:files].size).to eq(200)
  end

  it "keeps the old text when a restored turn had no tool steps" do
    expect(described_class.failed("HTTP 500", restored: true)[:content])
      .to eq("[SYSTEM: the previous turn failed before any answer: HTTP 500. The message went back to the user, who may send it again.]")
  end

  it "keeps a kept failure's note out of restored_failure (no prompt went back)" do
    expect(described_class.restored_failure([described_class.failed("HTTP 500", steps: 2)])).to be_nil
  end

  it "reads the summary of either failed note at the tail, behind context notes" do
    context = { role: "system", content: "[CONTEXT: x]" }
    expect(described_class.failure_summary([described_class.failed("HTTP 500: a. b", steps: 2), context])).to eq("HTTP 500: a. b")
    expect(described_class.failure_summary([described_class.failed("HTTP 500: boom", steps: 1, continued: true)])).to eq("HTTP 500: boom")
    expect(described_class.failure_summary([described_class.failed("HTTP 500: boom", restored: true)])).to eq("HTTP 500: boom")
    expect(described_class.failure_summary([described_class.failed("HTTP 500: boom")])).to eq("HTTP 500: boom")
    expect(described_class.failure_summary([described_class.cancelled(:user)])).to be_nil
    expect(described_class.failure_summary([])).to be_nil
  end

  # Codes beside words: the readers take the marker, so a reworded note
  # still reads; an older chi's note (no marker) reads by its words.
  it "marks a failed note with its summary and kept steps, read first; an older note by its words" do
    rolled = described_class.failed("HTTP 500\nboom")
    kept = described_class.failed("HTTP 500", steps: 2)
    expect(rolled).to include(failed: "HTTP 500 boom")
    expect(rolled).not_to have_key(:kept)
    expect(kept).to include(failed: "HTTP 500", kept: 2)
    expect(described_class.failure(rolled)).to eq(summary: "HTTP 500 boom", kept: nil)
    expect(described_class.failure({ role: "system", kind: "turn_note", content: "x", failed: "s", kept: 1 }))
      .to eq(summary: "s", kept: 1)
    expect(described_class.failure(described_class.cancelled(:user))).to be_nil

    reworded = kept.merge(content: "[SYSTEM: something else entirely]")
    expect(described_class.failure_summary([reworded])).to eq("HTTP 500")
    older = kept.except(:failed, :kept)
    expect(described_class.failure_summary([older])).to eq("HTTP 500")
  end

  it "says a restored prompt went back to the user" do
    expect(described_class.failed("HTTP 500", restored: true)[:content]).to end_with("The message went back to the user, who may send it again.]")
  end

  it "says how a cancel ended: nothing shown, or the reply (an answer or narration) cut off" do
    expect(described_class.cancelled(:ctrl_c, seconds: 6.4)[:content])
      .to eq("[SYSTEM: the previous turn was cancelled (ctrl-c) after 6s; no answer had been shown.]")
    expect(described_class.cancelled("user", seconds: 40, shown: true)[:content])
      .to eq("[SYSTEM: the previous turn was cancelled (user) after 40s; the reply above ends where it was cut off.]")
    expect(described_class.cancelled(nil)[:content]).to eq("[SYSTEM: the previous turn was cancelled; no answer had been shown.]")
  end

  it "names the hook that stopped the turn and why, as far as known" do
    expect(described_class.cancelled(:hook, seconds: 30,
                                    stopped_by: Samagotchi::Cut.hook(by: "loop-guard", reason: "repeating  itself"))[:content])
      .to eq("[SYSTEM: the previous turn was cancelled (hook loop-guard: repeating itself) after 30s; no answer had been shown.]")
    expect(described_class.cancelled(:hook, stopped_by: Samagotchi::Cut.hook(by: "check-in", reason: ""))[:content])
      .to start_with("[SYSTEM: the previous turn was cancelled (hook check-in);")
    expect(described_class.cancelled(:hook, stopped_by: nil)[:content]).to start_with("[SYSTEM: the previous turn was cancelled (hook);")
  end

  it "lists the background tasks a cancel left running, on one line and capped" do
    tasks = [{ id: "t1", command: "make   test\n  --verbose" }, { id: "t2", command: "x" * 80 }]
    expect(described_class.cancelled(:user, seconds: 212, running_tasks: tasks)[:content])
      .to eq("[SYSTEM: the previous turn was cancelled (user) after 212s; no answer had been shown. " \
             "Still running: task t1 (make test --verbose), task t2 (#{"x" * 59}…). " \
             "Continue with task_wait <id> or stop with task_stop <id>.]")

    many = (1..7).map { |i| { id: "t#{i}", command: "c#{i}" } }
    capped = described_class.cancelled(nil, running_tasks: many)[:content]
    expect(capped).to include("task t5 (c5), 2 more (task_list).")
    expect(capped).not_to include("t6")
  end

  it "marks both retry nudges, and says who cut a generation and why" do
    cut = described_class.cut_retry("loop-guard", "its thinking kept\nrepeating itself")

    expect(cut[:content]).to eq("[SYSTEM: your last reply was cut off by loop-guard: its thinking kept repeating itself. " \
                                "Don't start the same reasoning again; continue the task with your next tool call, " \
                                "or answer if it is done.]")
    expect([cut, described_class.empty_retry]).to all(satisfy { |note| described_class.retry_nudge?(note) && described_class.note?(note) })
    expect(described_class.retry_nudge?({ retry_nudge: true })).to be(true)
    expect(described_class.retry_nudge?(described_class.empty)).to be(false)
  end

  it "says an empty turn left the message unanswered" do
    expect(described_class.empty[:content]).to include("no visible answer").and include("still unanswered")
  end

  it "reads back a restored failure's summary from the tail, behind context notes" do
    context = { role: "system", content: "ctx", kind: "context_note" }
    user = { role: "user", content: "hi" }
    restored = described_class.failed("server error from host main: HTTP 500: boom", restored: true)
    expect(described_class.restored_failure([user, restored, context])).to eq("server error from host main: HTTP 500: boom")
    reloaded = Samagotchi::SessionMessages.restore(JSON.parse(JSON.generate([restored])))
    expect(described_class.restored_failure(reloaded)).to eq("server error from host main: HTTP 500: boom")
    expect(described_class.restored_failure([restored, user])).to be_nil
    expect(described_class.restored_failure([described_class.failed("HTTP 500")])).to be_nil
    expect(described_class.restored_failure([described_class.empty])).to be_nil
    expect(described_class.restored_failure([])).to be_nil
  end
end
