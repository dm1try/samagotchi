# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require_relative "support/worker_fixtures"
require "samagotchi/reply_wait"
require "samagotchi/parent_report"
require "samagotchi/session_manager"

# A session's next reply: an output/ file past the caller's cursor, or the
# reason none will come.
RSpec.describe Samagotchi::ReplyWait do
  include WorkerFixtures

  # A reply's session left running in the fixture never gets the worker's
  # save that ReplyWait.settled waits up to SETTLE_SECONDS (1 s) for: 0.1 s
  # here, but in an example about that wait (:real_settle).
  before { |example| stub_const("Samagotchi::ReplyWait::SETTLE_SECONDS", 0.1) unless example.metadata[:real_settle] }

  let(:tmpdir) { Dir.mktmpdir("reply-wait") }
  let(:session) { make(status: "running") }
  let(:threads) { [] }
  let(:locks) { [] }

  after do
    threads.each(&:join)
    locks.each(&:release)
    FileUtils.rm_rf(tmpdir)
  end

  def make(status:)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w").tap do |s|
      s.status = status
      s.save(state_dir: tmpdir)
    end
  end

  def set(status: nil, pending_question: :keep, last_prompt: nil)
    s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
    s.status = status if status
    s.pending_question = pending_question unless pending_question == :keep
    s.last_prompt = last_prompt if last_prompt
    s.save(state_dir: tmpdir)
  end

  # A live worker holds the session (the owner lock), so its question waits for an answer.
  def own_by_worker
    lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), kind: "worker")
    locks << lock
  end

  def write_reply(text)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), text)
  end

  # Runs the block on a thread once the wait has looked (+delay+ nil), or
  # after +delay+ seconds when the time itself matters.
  def later(delay = nil, &)
    threads << Thread.new do
      # sleep-ok: a delay is given only where the time is the behaviour (a save inside the settle wait)
      delay ? sleep(delay) : looked(1)
      yield
    end
  end

  # The looks the example's waits made: each poll calls its interject.
  def polls = (@polls ||= [0])

  # Blocks until the waits made +count+ more looks: 2 is a whole look at
  # what the caller set just before.
  def looked(count)
    start = polls[0]
    wait_for("the wait to look #{count} more time(s)") { polls[0] >= start + count }
  end

  # Blocks until each of +counters+ (a wait's own looks: #wait's
  # +counter:+) made +count+ more: two waits sharing #polls could see one
  # wait's looks stand for the other's.
  def each_looked(counters, count)
    starts = counters.map { |c| c[0] }
    wait_for("each wait to look #{count} more time(s)") do
      counters.zip(starts).all? { |c, start| c[0] >= start + count }
    end
  end

  def wait(cursor: nil, timeout: 5, interject: nil, counter: nil, **opts)
    counting = lambda do
      interject&.call
      polls[0] += 1
      counter[0] += 1 if counter
    end
    described_class.call(session.id, state_dir: tmpdir, cursor: cursor, timeout: timeout, poll_interval: 0.02, interject: counting, **opts)
  end

  describe "the session it hands back (a caller's next baseline)" do
    it "is the session the deciding look loaded" do
      set(status: "error", last_prompt: "boom")
      expect(wait.session.status).to eq("error")
    end

    it "for a reply found before the worker's save, is the session after that save", :real_settle do
      write_reply("hi") # the worker writes the reply, then saves idle with the turn's last_turn
      later(0.1) do
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "idle"
        s.last_turn = { "outcome" => "completed", "ended_at" => "2026-10-05T10:00:00.000Z" }
        s.save(state_dir: tmpdir)
      end

      result = wait
      expect(result.status).to eq(:done)
      expect(result.session.last_turn.ended_at).to eq("2026-10-05T10:00:00.000Z")
    end
  end

  it "returns a reply file past the cursor, with its name as the next cursor" do
    write_reply("old")
    cursor = described_class.newest_reply(session.id, state_dir: tmpdir)
    later { write_reply("new") }

    result = wait(cursor: cursor)
    expect(result.status).to eq(:done)
    expect(result.text).to eq("new")
    expect(result.file).to be > cursor
  end

  it "takes any reply with no cursor" do
    write_reply("there already")
    expect(wait.text).to eq("there already")
  end

  it "ends without a reply when the session ran and went idle" do
    later { set(status: "idle") }
    expect(wait.status).to eq(:no_reply)
  end

  it "keeps waiting on a session it never saw running (a message not picked up yet)" do
    set(status: "idle")
    later do
      set(status: "running")
      looked(2)
      write_reply("late")
      set(status: "idle")
    end
    expect(wait.text).to eq("late")
  end

  it "returns a pending question" do
    own_by_worker
    set(pending_question: { id: "q1", kind: "approval", question: "Run rm?" })
    result = wait
    expect(result.status).to eq(:waiting_for_answer)
    expect(result.question).to have_attributes(id: "q1", kind: "approval")
  end

  it "does not report a question a dead worker left: it waits for no one, and the worker is gone" do
    set(pending_question: { id: "q1", question: "Which?" })

    expect(wait(timeout: 0.2).status).to eq(:timeout)
    expect(wait(owner_grace: 0.1).status).to eq(:worker_gone)
  end

  it "does not report a question a one-turn chi run holds" do
    locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), kind: "tui")
    set(pending_question: { id: "q1", question: "Which?" })

    expect(wait(timeout: 0.2).status).to eq(:timeout)
  end

  it "returns a failed or stopped worker" do
    set(status: "error", last_prompt: "boom ")
    expect(wait).to have_attributes(status: :error, text: "boom")

    set(status: "stopped")
    expect(wait.status).to eq(:stopped)
  end

  it "says of a failed worker whether the awaited message still waits, as it is after the error" do
    dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)
    set(status: "error", last_prompt: "boom")
    expect(wait(turn: "x1").message_kept).to be_nil

    file = Samagotchi::SessionInbox.write_input(dir, prompt: "hi", enqueued_id: "x1")
    expect(wait(turn: "x1")).to have_attributes(status: :error, text: "boom", message_kept: true)
    expect(wait(turn: "x2").message_kept).to be_nil
    expect(wait.message_kept).to be_nil

    Samagotchi::SessionInbox.claim_input_file(file)
    expect(wait(turn: "x1").message_kept).to be_nil
  end

  it "says of a gone worker whether the message still waits: its file, or a first prompt no worker took" do
    s = make(status: "running")
    s.first_turn_id = "f1"
    s.last_prompt = "first"
    s.save(state_dir: tmpdir)
    gone = lambda do |turn|
      described_class.call(s.id, state_dir: tmpdir, cursor: nil, poll_interval: 0.01, timeout: 5, owner_grace: 0.05, turn: turn)
    end
    expect(gone.call("f1")).to have_attributes(status: :worker_gone, message_kept: true)
    expect(gone.call("x1")).to have_attributes(status: :worker_gone, message_kept: nil)
    Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(s.id, state_dir: tmpdir), prompt: "hi", enqueued_id: "x1")
    expect(gone.call("x1").message_kept).to be(true)

    s.messages = [{ role: "user", content: "first" }]
    s.save(state_dir: tmpdir)
    expect(gone.call("f1")).to have_attributes(status: :worker_gone, message_kept: nil)
  end

  describe "an earlier worker's error, there before the message" do
    before { set(status: "error", last_prompt: "boom") }

    def dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)

    # The start's marker, then the worker's lock, then (+settle+) its save.
    def start_worker(settle: true)
      Samagotchi::StartingMarker.mark(session.id, state_dir: tmpdir)
      later do
        own_by_worker
        Samagotchi::StartingMarker.clear(session.id, state_dir: tmpdir)
        looked(2)
        set(status: "idle") if settle
        looked(2)
        yield
      end
    end

    it "doesn't end the wait while a worker is starting, nor before it settled the error" do
      start_worker { Samagotchi::SessionInbox.write_output(dir, "the answer", enqueued_id: "x1") }
      expect(wait(turn: "x1")).to have_attributes(status: :done, text: "the answer")
    end

    it "ends it when the start dies" do
      Samagotchi::StartingMarker.mark(session.id, state_dir: tmpdir)
      later { Samagotchi::StartingMarker.clear(session.id, state_dir: tmpdir) }
      expect(wait(turn: "x1")).to have_attributes(status: :error, text: "boom")
    end

    it "ends it at once when the new worker crashes for the same reason, settled between or not" do
      [true, false].each do |settle|
        # Not marked leaving yet, as when Worker#crashed rings the parent.
        start_worker(settle: settle) { set(status: "error", last_prompt: "boom") }
        expect(wait(turn: "x1", timeout: 5)).to have_attributes(status: :error, text: "boom")
        threads.each(&:join)
        locks.pop.release
      end
    end
  end

  it "ends on an error that came after the wait began, though a worker starts" do
    later do
      Samagotchi::StartingMarker.mark(session.id, state_dir: tmpdir)
      set(status: "error", last_prompt: "boom")
    end
    expect(wait(turn: "x1")).to have_attributes(status: :error, text: "boom")
  end

  # The worker queues its first prompt, then marks the session: a wait that
  # looked at the inbox before both reads it again.
  it "reads the kept message after the error, not from before it" do
    dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)
    allow(Samagotchi::Session).to receive(:load).and_wrap_original do |original, *args, **kwargs|
      unless @crashed
        @crashed = true
        Samagotchi::SessionInbox.write_input(dir, prompt: "hi", enqueued_id: "x1")
        set(status: "error", last_prompt: "boom")
      end
      original.call(*args, **kwargs)
    end
    expect(wait(turn: "x1")).to have_attributes(status: :error, message_kept: true)
  end

  it "stops when cancelled" do
    flag = [false]
    later { flag[0] = true }
    expect(wait(cancelled: -> { flag[0] }).status).to eq(:canceled)
  end

  describe "a message waiting for the caller's turn (message_waiting:)" do
    let(:flag) { [false] }

    it "ends the wait at once with :message_waiting, and the session untouched" do
      result = wait(message_waiting: -> { true })
      expect(result.status).to eq(:message_waiting)
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).to eq("running")
    end

    it "ends a wait that began before the message, within a poll, though the deadline is far" do
      flag = [false]
      later { flag[0] = true }
      expect(wait(timeout: 30, message_waiting: -> { flag[0] }).status).to eq(:message_waiting)
    end

    it "is nothing by default" do
      expect(wait(timeout: 0).status).to eq(:timeout)
    end

    it "lets an arrived reply win" do
      write_reply("the reply")
      expect(wait(message_waiting: -> { true })).to have_attributes(status: :done, text: "the reply")
    end

    it "lets a cancel win" do
      expect(wait(cancelled: -> { true }, message_waiting: -> { true }).status).to eq(:canceled)
    end

    it "lets a failed worker and a question win" do
      set(status: "error", last_prompt: "boom")
      expect(wait(message_waiting: -> { true }).status).to eq(:error)

      set(status: "running", pending_question: { id: "q1", question: "Which?" }, last_prompt: "x")
      own_by_worker
      expect(wait(message_waiting: -> { true }).status).to eq(:waiting_for_answer)
    end

    it "lets a gone worker (past its grace) win over a message that comes later" do
      later(0.3) { flag[0] = true }
      expect(wait(owner_grace: 0.05, message_waiting: -> { flag[0] }).status).to eq(:worker_gone)
    end
  end

  it "times out, and waits with no limit on nil" do
    expect(wait(timeout: 0).status).to eq(:timeout)

    later { write_reply("eventually") }
    expect(wait(timeout: nil).text).to eq("eventually")
  end

  it "calls interject once a poll, and doesn't count its time against the timeout" do
    # The first interject outlasts the timeout; the reply comes from the
    # second, so the wait has to poll again after it (no thread timing).
    calls = 0
    interject = lambda do
      calls += 1
      sleep(0.5) if calls == 1 # sleep-ok: the interject's own time, longer than the timeout, is the behaviour
      write_reply("after the interject") if calls == 2
    end
    result = wait(timeout: 0.3, interject: interject)
    expect(result.text).to eq("after the interject")
    expect(calls).to eq(2)
  end

  it "stops right after an interject during which the wait was cancelled" do
    flag = [false]
    expect(wait(interject: -> { flag[0] = true }, cancelled: -> { flag[0] }).status).to eq(:canceled)
  end

  describe "with a baseline" do
    let(:session) { make(status: "idle") }

    it "ends when a turn ended since and it is idle, though never seen running (a turn that failed within one poll)" do
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.messages << { role: "user", content: "[turn failed]" }
      s.last_turn = { "outcome" => "failed", "ended_at" => "2026-10-04T10:00:00.000+00:00" }
      s.save(state_dir: tmpdir)

      expect(wait(baseline: baseline).to_h).to include(status: :no_reply, outcome: "failed")
    end

    it "waits on past a note that joined between turns (a new worker's context note before the message's turn)" do
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.messages << { role: "system", content: "[CONTEXT NOTE from context notes]", kind: "note" }
      s.save(state_dir: tmpdir)
      later { write_reply("the answer") }

      expect(wait(baseline: baseline).to_h).to include(status: :done, text: "the answer")
    end

    it "says a turn ran out of iterations when its last_turn is marked exhausted (nobody asked to continue)" do
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.last_turn = { "outcome" => "completed", "ended_at" => "2026-10-03T10:00:00.000+00:00", "exhausted" => true, "limit" => 3 }
      s.save(state_dir: tmpdir)

      result = wait(baseline: baseline)
      expect(result.to_h).to include(status: :no_reply, outcome: "exhausted", limit: 3)
    end

    it "says why the turn stopped, from its last_turn: a failure's kind, a cancel's reason and who" do
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.last_turn = { "outcome" => "failed", "ended_at" => "2026-10-04T10:00:00.000+00:00", "error_kind" => "credits",
                      "retryable" => false }
      s.save(state_dir: tmpdir)
      expect(wait(baseline: baseline).to_h).to include(status: :no_reply, outcome: "failed", error_kind: "credits",
                                                       retryable: false, stopped_by: nil, cancel_reason: nil)

      baseline = described_class.baseline_of(s)
      s.last_turn = { "outcome" => "canceled", "ended_at" => "2026-10-04T10:01:00.000+00:00", "cancel_reason" => "hook",
                      "stopped_by" => "loop-guard" }
      s.save(state_dir: tmpdir)
      expect(wait(baseline: baseline).to_h).to include(outcome: "canceled", cancel_reason: "hook", stopped_by: "loop-guard",
                                                       error_kind: nil)
    end

    it "reads a failed turn whose work stayed: its kept_steps, and the summary from its note" do
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.messages << Samagotchi::TurnNote.failed("out of credits on host or: x", steps: 2)
      s.last_turn = { "outcome" => "failed", "ended_at" => "2026-10-04T10:00:00.000+00:00", "error_kind" => "credits",
                      "kept_steps" => 2 }
      s.save(state_dir: tmpdir)

      expect(wait(baseline: baseline).to_h).to include(status: :no_reply, outcome: "failed", kept_steps: 2,
                                                       text: "out of credits on host or: x")
    end

    # A worker died in a turn (the file says running, with its mark); the
    # message's own worker settles that turn (idle, same last_turn), then
    # runs the message's turn: only that turn's end ends the wait.
    it "waits on past a dead worker's turn going idle as it is settled, until a turn ends since the baseline" do
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.last_turn = { "outcome" => "completed", "ended_at" => "2026-10-04T10:00:00.000+00:00" }
      s.interrupted_turn = { "id" => "t0", "iteration" => 3 }
      s.status = "running"
      s.save(state_dir: tmpdir)
      baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
      later do
        set(status: "idle")
        looked(2)
        set(status: "running")
      end

      expect(wait(baseline: baseline, timeout: 0.6).status).to eq(:timeout)

      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.status = "idle"
      s.last_turn = { "outcome" => "canceled", "ended_at" => "2026-10-04T10:05:00.000+00:00", "cancel_reason" => "user" }
      s.save(state_dir: tmpdir)
      expect(wait(baseline: baseline).to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "user")
    end

    it "ignores the question pending at the baseline, not a new one" do
      own_by_worker
      set(pending_question: { id: "old", question: "Old?" })
      later { set(pending_question: { id: "new", question: "New?" }) }

      expect(wait(baseline: described_class::Baseline.new(messages: 0, question_id: "old")).question).to have_attributes(id: "new")
    end
  end

  # The turn that ended before the baseline (chi send --wait with no message,
  # on a session that went idle in the gap between waits): its end is the
  # answer, not a wait that times out "running".
  describe "with ended_before: (a settled session's finished turn)" do
    let(:dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }

    # The worker's order: the turn ends (last_turn gets its ended_at), then
    # its reply is written, at least as new.
    def finish(outcome:, seconds_ago: 2, **facts)
      Samagotchi::Session.load(session.id, state_dir: tmpdir).tap do |s|
        s.status = "idle"
        s.last_turn = Samagotchi::LastTurn.new(outcome: outcome,
                                               ended_at: (Time.now - seconds_ago).iso8601(3), **facts)
        s.save(state_dir: tmpdir)
      end
    end

    def baseline
      described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))
    end

    it "returns the finished turn's reply, at the cursor, not past it" do
      finish(outcome: "completed")
      write_reply("the finished answer")

      result = wait(cursor: described_class.newest_reply(session.id, state_dir: tmpdir),
                    baseline: baseline, ended_before: true)
      expect(result.status).to eq(:done)
      expect(result.text).to eq("the finished answer")
    end

    it "recognizes a reply written in a different time zone than the reader" do
      original_tz = ENV["TZ"]
      begin
        ENV["TZ"] = "America/Los_Angeles"
        finish(outcome: "completed")
        write_reply("the finished answer")
        cursor = described_class.newest_reply(session.id, state_dir: tmpdir)

        ENV["TZ"] = "UTC"
        result = wait(cursor: cursor, baseline: baseline, ended_before: true)

        expect(result.status).to eq(:done)
        expect(result.text).to eq("the finished answer")
      ensure
        original_tz ? ENV["TZ"] = original_tz : ENV.delete("TZ")
      end
    end

    it "returns the finished turn's no-reply outcome when its newest reply is an earlier turn's" do
      # The earlier turn's reply is older than the finished turn's end
      # (it was written at the earlier turn's, so it predates this one): the
      # end is 10 ms on, past the millisecond its ended_at keeps.
      write_reply("an earlier answer")
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.status = "idle"
      s.last_turn = Samagotchi::LastTurn.new(outcome: "failed", ended_at: (Time.now + 0.01).iso8601(3),
                                             error_kind: "server")
      s.save(state_dir: tmpdir)

      result = wait(cursor: described_class.newest_reply(session.id, state_dir: tmpdir),
                    baseline: baseline, ended_before: true)
      expect(result.to_h).to include(status: :no_reply, outcome: "failed", error_kind: "server")
    end

    it "returns the finished turn's no-reply outcome with no reply at all" do
      finish(outcome: "canceled", cancel_reason: "user")

      result = wait(baseline: baseline, ended_before: true)
      expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "user")
    end

    it "with no last_turn at the baseline (a session that never ran), still reports a turn that ends since" do
      set(status: "idle")
      base = baseline
      later do
        write_reply("the first answer")
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: Time.now.iso8601(3))
        s.save(state_dir: tmpdir)
      end

      expect(wait(baseline: base, ended_before: true).text).to eq("the first answer")
    end

    it "does not end on the settled turn while another runs; a turn that ends since still comes back" do
      # A message the user sent from the web in the gap starts before the
      # first look: the branch wants an idle session, so it waits on, and a
      # turn that ends since the baseline still comes back as the next reply.
      finish(outcome: "failed")
      base = baseline
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.status = "running"
      s.interrupted_turn = { "iteration" => 1, "enqueued_id" => "n1" }
      s.save(state_dir: tmpdir)
      later do
        write_reply("the new turn's answer")
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "idle"
        s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: Time.now.iso8601(3), enqueued_id: "n1")
        s.save(state_dir: tmpdir)
      end

      expect(wait(baseline: base, ended_before: true).text).to eq("the new turn's answer")
    end
  end

  describe "with turn: (a queued message's own turn)" do
    let(:dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }

    def write_turn_reply(text, id)
      Samagotchi::SessionInbox.write_output(dir, text, enqueued_id: id)
    end

    def queue_input(id)
      Samagotchi::SessionInbox.write_input(dir, prompt: "later", enqueued_id: id, delivery: "queue")
    end

    # The worker takes the queued file for its turn.
    def claim(id)
      file = Samagotchi::SessionInbox.find_new_input_files(dir).find { |f| File.read(f).include?(id) }
      Samagotchi::SessionInbox.claim_input_file(file)
    end

    def end_turn(id, outcome: "completed", **facts)
      s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      s.status = "idle"
      s.last_turn = Samagotchi::LastTurn.new(outcome: outcome, ended_at: Time.now.iso8601(3), enqueued_id: id, **facts)
      s.save(state_dir: tmpdir)
    end

    def baseline = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))

    it "skips the running turn's reply and end, and returns its own reply" do
      queue_input("q1")
      base = baseline
      later do
        write_turn_reply("running answer", "r0")
        end_turn("r0")
        claim("q1")
        set(status: "running")
        looked(2)
        write_turn_reply("answer to q1", "q1")
        end_turn("q1")
      end

      result = wait(baseline: base, turn: "q1")
      expect(result.status).to eq(:done)
      expect(result.text).to eq("answer to q1")
      expect(result.file).to end_with("-q1.txt")
    end

    it "gives two queued turns each their own reply" do
      queue_input("q1")
      queue_input("q2")
      base = baseline
      later do
        claim("q1")
        write_turn_reply("one", "q1")
        end_turn("q1")
        claim("q2")
        set(status: "running")
        write_turn_reply("two", "q2")
        end_turn("q2")
      end

      first = Thread.new { wait(baseline: base, turn: "q1") }
      expect(wait(baseline: base, turn: "q2").text).to eq("two")
      expect(first.value.text).to eq("one")
    end

    it "ends on its own turn that left no reply (failed, canceled, empty) with that turn's outcome" do
      queue_input("q1")
      base = baseline
      later do
        end_turn("r0") # the running turn ends: not this wait's
        looked(2)
        claim("q1")
        end_turn("q1", outcome: "canceled", cancel_reason: "user")
      end

      result = wait(baseline: base, turn: "q1")
      expect(result.status).to eq(:no_reply)
      expect(result.outcome).to eq("canceled")
      expect(result.cancel_reason).to eq("user")
    end

    it "reports a turn canceled by a session stop (session_stopped) as canceled, like manual" do
      queue_input("q1")
      later do
        claim("q1")
        end_turn("q1", outcome: "canceled", cancel_reason: "session_stopped")
      end

      result = wait(baseline: baseline, turn: "q1")
      expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "session_stopped")
      expect(Samagotchi::ParentReport.json_line(result, session_id: session.id))
        .to include('"status":"canceled"', '"cancel_reason":"session_stopped"')
    end

    it "ends with :no_reply, outcome removed, when its queued input is taken back before it runs" do
      queue_input("q1")
      base = baseline
      set(status: "running")
      later do
        looked(2)
        Samagotchi::SessionInbox.take_queued_input(dir, "q1")
      end

      result = wait(baseline: base, turn: "q1", queued: true, timeout: 5)
      expect(result.to_h).to include(status: :no_reply, outcome: "removed")
      expect(result.session).to be_a(Samagotchi::Session)
      expect(Samagotchi::ParentReport.status(result)).to eq("removed")
      expect(Samagotchi::ParentReport.detail(result, session_id: session.id)).to include("the queued message was removed")
    end

    describe "a removal half done (tombstone first, then the claim)" do
      def tombstone(id)
        FileUtils.mkdir_p(File.join(dir, "input", "removed"))
        File.write(File.join(dir, "input", "removed", id), "")
      end

      def run_other(id)
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "running"
        s.interrupted_turn = { "iteration" => 1, "enqueued_id" => id }
        s.save(state_dir: tmpdir)
      end

      it "never reads the claimed, tombstoned input as merged into the running turn" do
        queue_input("q1")
        run_other("a1")
        tombstone("q1")
        processing = claim("q1") # the removal's claim, before its delete
        write_turn_reply("a1 answer", "a1")
        later do
          looked(2)
          FileUtils.rm_f(processing)
        end

        # queued: false: an image message, or a first look after the claim.
        expect(wait(baseline: baseline, turn: "q1").to_h).to include(status: :no_reply, outcome: "removed")
      end

      it "is not removed by a stray tombstone once its turn ran (a worker killed between tombstone and claim)" do
        queue_input("q1")
        tombstone("q1")
        FileUtils.rm_f(claim("q1")) # the next worker ran it as a turn
        write_turn_reply("q1 answer", "q1")
        end_turn("q1")

        expect(wait(baseline: baseline, turn: "q1", queued: true, timeout: 2).to_h)
          .to include(status: :done, text: "q1 answer")
      end

      it "is not removed while a turn's claim holds the file (the removal lost and takes its tombstone back)" do
        queue_input("q1")
        set(status: "running")
        tombstone("q1")
        claim("q1") # the turn's claim won
        later do
          looked(2)
          FileUtils.rm_f(File.join(dir, "input", "removed", "q1"))
          write_turn_reply("q1 answer", "q1")
          end_turn("q1")
        end

        expect(wait(baseline: baseline, turn: "q1", queued: true).text).to eq("q1 answer")
      end
    end

    it "ends on its own end seen while a next queued turn already runs" do
      queue_input("q1")
      queue_input("q2")
      later do
        claim("q1")
        end_turn("q1", outcome: "failed")
        claim("q2")
        set(status: "running")
      end

      expect(wait(baseline: baseline, turn: "q1").outcome).to eq("failed")
    end

    describe "a turn its worker died in (TurnCheckpoint.settle)" do
      # The worker claims +id+ and runs it: the session file holds its
      # checkpoint mark.
      def run_turn(id)
        claim(id)
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "running"
        s.interrupted_turn = Samagotchi::InterruptedTurn.new(started_at: Time.now.iso8601(3), at: Time.now.iso8601(3),
                                                             iteration: 1, enqueued_id: id)
        s.save(state_dir: tmpdir)
      end

      # The worker is killed; the next one settles the turn (Worker#settle_interrupted_turn).
      def die_and_settle
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        Samagotchi::TurnCheckpoint.settle(s, session_dir: dir)
        s.save(state_dir: tmpdir)
      end

      before { set(status: "idle") }

      it "ends its queued wait as canceled (worker_stopped), not at the timeout, seen running or not" do
        queue_input("q1")
        base = baseline
        later do
          run_turn("q1")
          looked(2)
          die_and_settle
        end

        result = wait(baseline: base, turn: "q1", queued: true, timeout: 5)
        expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped")
        expect(result.session).to be_a(Samagotchi::Session)
        expect(Samagotchi::ParentReport.status(result)).to eq("canceled")
        expect(Samagotchi::ParentReport.detail(result, session_id: session.id)).to include("its worker exited mid-turn")

        # A wait that starts after the settle, for the same turn, ends the same way.
        expect(described_class.known_turn?(Samagotchi::Session.load(session.id, state_dir: tmpdir), session_dir: dir, turn: "q1"))
          .to be(true)
        expect(wait(baseline: baseline, turn: "q1", timeout: 1).to_h).to include(status: :no_reply, cancel_reason: "worker_stopped")
      end

      it "does not end a later send's wait: B waits for its own turn, past A's settle" do
        queue_input("a1")
        queue_input("b1")
        base = baseline
        later do
          run_turn("a1")
          die_and_settle
          looked(2)
          run_turn("b1")
          write_turn_reply("answer to b1", "b1")
          end_turn("b1")
        end

        a = Thread.new { wait(baseline: base, turn: "a1") }
        b = wait(baseline: base, turn: "b1")
        expect(b.to_h).to include(status: :done, text: "answer to b1")
        expect(a.value.to_h).to include(status: :no_reply, cancel_reason: "worker_stopped")
      end

      it "leaves a wait with no turn: to its own turn on a settle it never saw running (a send after the settle)" do
        base = baseline
        queue_input("a1")
        run_turn("a1")
        die_and_settle

        expect(wait(baseline: base, timeout: 0.5).status).to eq(:timeout)
      end

      # A turn with no id (a session's first prompt, a reminder or wake
      # turn) seen running by chi send --wait with no message: own_turn has
      # no id to wait for, so the wait is a plain one.
      it "ends a wait with no turn: on the settle of the turn it saw running (chi send --wait, nothing sent)" do
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "running"
        s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: "2026-10-04T10:00:00.000+00:00")
        s.interrupted_turn = Samagotchi::InterruptedTurn.new(started_at: Time.now.iso8601(3), iteration: 2)
        s.save(state_dir: tmpdir)
        base = baseline
        later do
          looked(2)
          die_and_settle
        end

        result = wait(baseline: base, timeout: 5)
        expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped")
        expect(Samagotchi::ParentReport.status(result)).to eq("canceled")
      end

      describe "with a message sent into the running turn (a steer)" do
        def plain_input(id) = Samagotchi::SessionInbox.write_input(dir, prompt: "also", enqueued_id: id)

        before do
          queue_input("a1")
          run_turn("a1")
          plain_input("y1")
        end

        it "ends on the settle once the turn merged it (its file gone), with turn: or without" do
          base = baseline
          mine = [0]
          theirs = [0]
          later do
            # Both waits must see the turn running with its mark, each by
            # its own looks (a settle before a wait's first look is no
            # turn it saw: that one runs to its timeout).
            each_looked([mine, theirs], 2)
            # The drain merges it: its record, then its file goes.
            Samagotchi::SessionInbox.mark_merged(dir, "y1", into: "a1")
            FileUtils.rm_f(claim("y1"))
            each_looked([mine, theirs], 2)
            die_and_settle
          end

          plain = Thread.new { wait(baseline: base, timeout: 5, counter: theirs) }
          result = wait(baseline: base, turn: "y1", timeout: 5, counter: mine)
          expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped")
          join!(plain, "the plain wait")
          expect(plain.value.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped")
        end

        it "waits on past the settle while it is still to run (unmerged): its own turn's end is the answer" do
          base = baseline
          later do
            looked(2)
            die_and_settle
            looked(2)
            claim("y1") # the next worker runs it
            looked(2)
            s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
            s.status = "running"
            s.save(state_dir: tmpdir)
            looked(2)
            write_reply("answer to y1")
            end_turn("y1")
          end

          expect(wait(baseline: base, timeout: 5).to_h).to include(status: :done, text: "answer to y1")
        end
      end

      it "takes the turn's reply when its worker died after writing it (one outcome: the reply)" do
        queue_input("q1")
        base = baseline
        later do
          run_turn("q1")
          write_turn_reply("answer to q1", "q1") # then killed before its idle save
          die_and_settle
        end

        result = wait(baseline: base, turn: "q1", queued: true)
        expect(result.to_h).to include(status: :done, text: "answer to q1", outcome: nil, cancel_reason: nil)
      end

      it "ends on the settle, not the earlier end its last_turn still holds, for a continue turn that died" do
        own_by_worker
        queue_input("q1")
        later do
          claim("q1")
          end_turn("q1", exhausted: true, limit: 30) # the offer's turn
        end
        expect(wait(baseline: baseline, turn: "q1").outcome).to eq("exhausted")

        base = baseline # the continue answered
        later do
          s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          s.status = "running"
          s.interrupted_turn = Samagotchi::InterruptedTurn.new(started_at: Time.now.iso8601(3), iteration: 1, enqueued_id: "q1")
          s.save(state_dir: tmpdir)
          looked(2)
          die_and_settle
        end

        result = wait(baseline: base, turn: "q1")
        expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped", limit: nil)
      end
    end

    it "does not take the running turn's question asked after the send: it waits on (here to its timeout)" do
      own_by_worker
      queue_input("q1")
      base = baseline
      later { set(pending_question: { id: "approve", kind: "approval", question: "Run rm?" }) }

      expect(wait(baseline: base, turn: "q1", timeout: 0.4).status).to eq(:timeout)
    end

    it "takes a question its own turn asks once its input is claimed" do
      own_by_worker
      queue_input("q1")
      base = baseline
      later do
        end_turn("r0")
        claim("q1")
        set(status: "running")
        looked(2)
        set(pending_question: { id: "mine", kind: "approval", question: "Run ls?" })
      end

      result = wait(baseline: base, turn: "q1")
      expect(result.status).to eq(:waiting_for_answer)
      expect(result.question).to have_attributes(id: "mine")
    end

    it "takes its own continue offer (no reply, asked after its end)" do
      own_by_worker
      queue_input("q1")
      base = baseline
      later do
        claim("q1")
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "idle"
        s.pending_question = { id: "cont", kind: "continue", question: "Continue?" }
        s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: Time.now.iso8601(3), enqueued_id: "q1",
                                               exhausted: true, limit: 30)
        s.save(state_dir: tmpdir)
      end

      result = wait(baseline: base, turn: "q1")
      expect(result.status).to eq(:waiting_for_answer)
      expect(result.question).to have_attributes(id: "cont")
    end

    # The worker holds a participant's turn while the owner's Continue
    # offer stands (Worker#run_input_files): their wait says it waits for
    # the owner's answer, even with the offer standing as it began; an
    # owner's queued turn (the worker runs it, dropping the offer) waits on.
    it "says a participant's turn held by the owner's Continue offer waits for the answer" do
      own_by_worker
      set(status: "idle", pending_question: { id: "cont", kind: "continue", question: "Continue?" })
      Samagotchi::SessionInbox.write_input(dir, prompt: "is step 3 safe?", enqueued_id: "p1", delivery: "queue",
                                                author: "p:p_1")
      queue_input("q1")
      base = described_class.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir), question_id: "cont")

      result = wait(baseline: base, turn: "p1")
      expect(result.status).to eq(:waiting_for_answer)
      expect(result.question).to have_attributes(id: "cont")
      expect(wait(baseline: base, turn: "q1", timeout: 0.3).status).to eq(:timeout)
    end

    # A follow-up sent as a plain message (no queue) to a session that
    # looked idle: a turn starting at that moment may merge it as a steer,
    # and it never runs as a turn of its own.
    describe "an input another turn merged (a steer)" do
      def plain_input(id) = Samagotchi::SessionInbox.write_input(dir, prompt: "also", enqueued_id: id)

      # A drain merges it: the claimed file goes as it is read.
      def absorb(id, by:)
        FileUtils.rm_f(claim(id))
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "running"
        s.interrupted_turn = { "iteration" => 1, "enqueued_id" => by }.compact
        s.save(state_dir: tmpdir)
      end

      before { set(status: "idle") }

      # Its own turn keeps the claimed file until it ends: a look between
      # the claim and the turn's running save sees idle with an earlier
      # turn's end since the baseline, which is not the input's merge.
      it "waits on its own turn in its claim-to-save window, not an earlier turn's reply" do
        plain_input("y1")
        base = baseline
        later do
          write_reply("x0 answer")
          end_turn("x0")
          claim("y1")
          looked(2) # the look between the claim and the turn's running save
          s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          s.status = "running"
          s.interrupted_turn = { "iteration" => 1, "enqueued_id" => "y1" }
          s.save(state_dir: tmpdir)
          write_turn_reply("y1 answer", "y1")
          end_turn("y1")
        end

        expect(wait(baseline: base, turn: "y1").text).to eq("y1 answer")
      end

      # The worker says which turn took it (SessionInbox.mark_merged,
      # before the claimed file goes): the wait waits for that turn, not
      # for the next reply.
      describe "with its merge record (input/merged/<id>)" do
        def merge(id, into:)
          Samagotchi::SessionInbox.mark_merged(dir, id, into: into)
          absorb(id, by: into)
        end

        def run_turn(id)
          s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          s.status = "running"
          s.interrupted_turn = { "iteration" => 1, "enqueued_id" => id }
          s.save(state_dir: tmpdir)
        end

        # A participant's next-step line goes into their own running turn
        # (SessionInbox.turn_end_data?'s running author): waited on as
        # chi web waits for a participant (queued: false), it is followed in.
        it "follows a participant's line merged into their own turn: that turn's reply" do
          Samagotchi::SessionInbox.write_input(dir, prompt: "only step 3", enqueued_id: "y1", author: "p:p_1",
                                                    client_id: "participant:p_1")
          base = baseline
          later do
            merge("y1", into: "a1")
            looked(2)
            write_turn_reply("a1 answer", "a1")
            end_turn("a1")
          end

          expect(wait(baseline: base, turn: "y1").text).to eq("a1 answer")
        end

        # The wait reads the input's file, its merge and its taken record one
        # after the other; the drain may write between any two, having claimed
        # the file then or before the wait began.
        [false, true].product((1..6).to_a).each do |claimed, nth|
          it "follows it when the drain writes both records right after read #{nth}#{" of an input it had claimed" if claimed}" do
            plain_input("y1")
            run_turn("a1")
            base = baseline
            file = claim("y1") if claimed
            reads = 0
            drained = lambda do |original, *args|
              original.call(*args).tap do
                next unless (reads += 1) == nth

                file ||= claim("y1")
                Samagotchi::SessionInbox.mark_merged(dir, "y1", into: "a1")
                Samagotchi::KnownInput.mark_taken(dir, "y1", kind: "turn", digest: nil)
                FileUtils.rm_f(file)
              end
            end
            allow(Samagotchi::SessionInbox).to receive(:waiting_input_data).and_wrap_original(&drained)
            allow(Samagotchi::SessionInbox).to receive(:merged_into).and_wrap_original(&drained)
            allow(Samagotchi::KnownInput).to receive(:record).and_wrap_original(&drained)
            later do
              wait_for("the drain and a few more reads") { reads >= nth + 4 }
              write_turn_reply("a1 answer", "a1")
              end_turn("a1")
            end

            expect(wait(baseline: base, turn: "y1").text).to eq("a1 answer")
          end
        end

        it "ends on that turn's end, not on a next turn's reply" do
          plain_input("y1")
          base = baseline
          later do
            merge("y1", into: "a1")
            looked(2)
            end_turn("a1") # no reply
            run_turn("q2")
            write_turn_reply("q2 answer", "q2")
          end

          expect(wait(baseline: base, turn: "y1").to_h).to include(status: :no_reply, outcome: "completed")
        end

        it "returns that turn's reply, not a newer one written before it" do
          plain_input("y1")
          base = baseline
          later do
            merge("y1", into: "a1")
            looked(2)
            write_reply("someone else's answer")
            looked(2)
            write_turn_reply("a1 answer", "a1")
            end_turn("a1")
          end

          expect(wait(baseline: base, turn: "y1").text).to eq("a1 answer")
        end

        it "ends canceled (worker_stopped) when that turn's worker died in it and the next one settled it" do
          plain_input("y1")
          base = baseline
          later do
            Samagotchi::SessionInbox.mark_merged(dir, "y1", into: "a1")
            FileUtils.rm_f(claim("y1"))
            s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
            s.status = "running"
            s.interrupted_turn = Samagotchi::InterruptedTurn.new(started_at: Time.now.iso8601(3), iteration: 1, enqueued_id: "a1")
            s.save(state_dir: tmpdir)
            looked(2)
            s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
            Samagotchi::TurnCheckpoint.settle(s, session_dir: dir)
            s.save(state_dir: tmpdir)
          end

          expect(wait(baseline: base, turn: "y1").to_h).to include(status: :no_reply, outcome: "canceled",
                                                                   cancel_reason: "worker_stopped")
        end

        it "follows it into a turn already over at its first look: that turn's end, or no_reply once a later turn ended" do
          plain_input("y1")
          base = baseline
          merge("y1", into: "a1")
          write_turn_reply("a1 answer", "a1")
          end_turn("a1")
          expect(wait(baseline: base, turn: "y1", timeout: 2).text).to eq("a1 answer")

          plain_input("y2")
          base = baseline
          merge("y2", into: "a2")
          end_turn("a2")
          sleep(0.01) # sleep-ok: the later turn's ended_at must come after the record's at (ms precision)
          end_turn("x3")
          expect(wait(baseline: base, turn: "y2", timeout: 2).to_h).to include(status: :no_reply, outcome: nil)
        end

        it "says that turn's question is the answer's, and no other turn's" do
          own_by_worker
          plain_input("y1")
          base = baseline
          later do
            merge("y1", into: "a1")
            looked(2)
            set(pending_question: { id: "q-a1", kind: "ask", question: "Which?" })
          end

          expect(wait(baseline: base, turn: "y1").question).to have_attributes(id: "q-a1")
        end

        # A dequeue's tombstone that lost the claim to a drain (the merge
        # done, its file gone, before the dequeue takes the tombstone back).
        it "never reads a merged input as removed, even with a stray tombstone" do
          plain_input("y1")
          base = baseline
          merge("y1", into: "a1")
          FileUtils.mkdir_p(File.join(dir, "input", "removed"))
          File.write(File.join(dir, "input", "removed", "y1"), "")
          later do
            write_turn_reply("a1 answer", "a1")
            end_turn("a1")
          end

          expect(wait(baseline: base, turn: "y1").text).to eq("a1 answer")
        end

        it "names it a known turn (chi send --wait --turn), as its merge record says" do
          plain_input("y1")
          merge("y1", into: "a1")
          loaded = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          expect(described_class.known_turn?(loaded, session_dir: dir, turn: "y1")).to be(true)
          expect(described_class.known_turn?(loaded, session_dir: dir, turn: "y2")).to be(false)
        end

        it "names a turn that ended with its reply a known turn, though another turn ended since" do
          Samagotchi::SessionInbox.write_output(dir, "y3 answer", enqueued_id: "y3")
          loaded = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          expect(loaded.last_turn&.enqueued_id).not_to eq("y3")
          expect(described_class.known_turn?(loaded, session_dir: dir, turn: "y3")).to be(true)
        end

        it "never follows a queued input's record (it runs as its own turn)" do
          queue_input("q1")
          base = baseline
          Samagotchi::SessionInbox.mark_merged(dir, "q1", into: "a1")
          later do
            claim("q1")
            run_turn("q1")
            write_turn_reply("a1 answer", "a1")
            looked(2)
            write_turn_reply("q1 answer", "q1")
            end_turn("q1")
          end

          expect(wait(baseline: base, turn: "q1", queued: true).text).to eq("q1 answer")
        end
      end

      it "never takes another turn for a queued input: taken, it waits through the idle moment before its own turn" do
        queue_input("q1")
        base = baseline
        later do
          write_turn_reply("x answer", "x0")
          end_turn("x0")
          claim("q1")
          looked(2) # the look between the claim and the turn's running save sees idle, last_turn x0
          run_q1 = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          run_q1.status = "running"
          run_q1.interrupted_turn = { "iteration" => 1, "enqueued_id" => "q1" }
          run_q1.save(state_dir: tmpdir)
          write_turn_reply("q1 answer", "q1")
          end_turn("q1")
        end

        expect(wait(baseline: base, turn: "q1").text).to eq("q1 answer")
      end
    end

    # The turn a caller that sent nothing means (chi answer, chi send
    # --wait with no message): its input long taken.
    describe "on a turn already running or offered (own_turn)" do
      # The worker runs turn +id+: its checkpoint mark names it (nil: a
      # worker from before turn_ids).
      def run(id, pending_question: :keep)
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "running"
        s.interrupted_turn = { "started_at" => Time.now.iso8601(3), "iteration" => 1, "enqueued_id" => id }.compact
        s.pending_question = pending_question unless pending_question == :keep
        s.save(state_dir: tmpdir)
      end

      def offer(id, question_id: "cont")
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status = "idle"
        s.interrupted_turn = nil
        s.pending_question = { id: question_id, kind: "continue", question: "Continue?" }
        s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: Time.now.iso8601(3), enqueued_id: id,
                                               exhausted: true, limit: 30)
        s.save(state_dir: tmpdir)
      end

      def sidecar(features) = live_sidecar_fixture(dir, port: 1, features: features)

      def loaded = Samagotchi::Session.load(session.id, state_dir: tmpdir)

      describe ".own_turn" do
        it "is the running turn's, from its mark (no feature needed: only a new worker writes it)" do
          run("x1")
          expect(described_class.own_turn(loaded, session_dir: dir)).to eq("x1")
        end

        it "is nil for a running turn whose mark has no id (an older worker, a turn that ran no input)" do
          run(nil)
          expect(described_class.own_turn(loaded, session_dir: dir)).to be_nil
        end

        it "is the offer turn's while its continue offer stands, when the worker ties a continue turn to it" do
          offer("x1")
          sidecar(%w[delivery turn_ids])
          expect(described_class.own_turn(loaded, session_dir: dir)).to eq("x1")
        end

        it "is nil for an offer from a worker without turn_ids (its continue turn would carry no id)" do
          offer("x1")
          sidecar(["delivery"])
          expect(described_class.own_turn(loaded, session_dir: dir)).to be_nil
          FileUtils.rm_f(Samagotchi::WorkerSidecar.path(dir))
          expect(described_class.own_turn(loaded, session_dir: dir)).to be_nil
        end

        it "is nil for an idle session with no question, or another kind of question" do
          end_turn("x1")
          sidecar(["turn_ids"])
          expect(described_class.own_turn(loaded, session_dir: dir)).to be_nil
          set(pending_question: { id: "q", kind: "ask", question: "Which?" })
          expect(described_class.own_turn(loaded, session_dir: dir)).to be_nil
        end
      end

      it "returns the running turn's own reply, not a queued turn's newer one" do
        run("x1")
        base = baseline
        later do
          write_turn_reply("x1 answer", "x1")
          end_turn("x1")
          run("q1")
          write_turn_reply("q1 answer", "q1")
        end

        expect(wait(baseline: base, turn: "x1").text).to eq("x1 answer")
      end

      it "does not end on the exhausted turn's last_turn when its offer is answered from idle: the continue turn's reply comes" do
        own_by_worker
        offer("x1")
        base = described_class.baseline_of(loaded, question_id: "cont")
        later do
          run("x1", pending_question: nil)
          looked(2)
          write_turn_reply("continued", "x1")
          end_turn("x1")
        end

        result = wait(baseline: base, turn: "x1")
        expect(result.to_h).to include(status: :done, text: "continued")
      end

      it "takes a question the continue turn asks (its mark has the id last_turn already has)" do
        own_by_worker
        offer("x1")
        base = described_class.baseline_of(loaded, question_id: "cont")
        later { run("x1", pending_question: { id: "mine", kind: "approval", question: "Run ls?" }) }

        result = wait(baseline: base, turn: "x1")
        expect(result.to_h).to include(status: :waiting_for_answer)
        expect(result.question).to have_attributes(id: "mine")
      end

      it "does not take another turn's question: it waits on" do
        own_by_worker
        run("x1")
        base = baseline
        later do
          end_turn("other")
          run("q2", pending_question: { id: "theirs", kind: "approval", question: "Run rm?" })
        end

        # Its turn never recorded an end and another runs: lost, not that turn's question.
        expect(wait(baseline: base, turn: "x1", timeout: 2).to_h).to include(status: :no_reply, outcome: nil)
      end

      it "gives up on a lost turn (taken, another turn runs, last_turn not it) instead of sitting through the next" do
        run("x1")
        base = baseline
        # A new worker settled x1 (last_turn left alone) and runs q1.
        later { run("q1") }

        result = wait(baseline: base, turn: "x1", timeout: 2)
        expect(result.to_h).to include(status: :no_reply, outcome: nil)
      end

      it "is not lost while the next turn runs once its own end is recorded (last_turn looked at first)" do
        run("x1")
        base = baseline
        later do
          end_turn("x1", outcome: "failed")
          run("q1")
        end

        expect(wait(baseline: base, turn: "x1").outcome).to eq("failed")
      end

      it "ends with no reply when its turn ended without one and a next turn ran and ended between two looks" do
        run("x1")
        base = baseline
        later do
          end_turn("x1", outcome: "failed")
          run("q1")
          write_turn_reply("q1 answer", "q1")
          end_turn("q1")
        end

        result = wait(baseline: base, turn: "x1", poll_interval: 0.4, timeout: 3)
        expect(result.to_h).to include(status: :no_reply)
        expect(result.text).to be_nil
      end

      it "keeps the claimed rule for a mark with no id (a running worker from before): its question is the turn's" do
        own_by_worker
        run(nil)
        base = baseline
        later { run(nil, pending_question: { id: "mine", kind: "approval", question: "Run ls?" }) }

        expect(wait(baseline: base, turn: "x1").status).to eq(:waiting_for_answer)
      end
    end
  end

  it "reports a worker gone past the grace, not one that comes back" do
    owner = [nil]
    allow(Samagotchi::OwnerLock).to receive(:for_session) { owner[0] }
    expect(wait(owner_grace: 0.1).status).to eq(:worker_gone)

    # Gone for the first two looks only, far inside the grace however slow
    # the runner: no race between a thread's sleep and the wait's clock.
    looks = 0
    allow(Samagotchi::OwnerLock).to receive(:for_session) do
      looks += 1
      write_reply("came back") if looks == 5
      looks > 2 ? Samagotchi::OwnerLock::Owner.new(pid: 1) : nil
    end
    expect(wait(owner_grace: 1).text).to eq("came back")
    expect(looks).to be >= 5
  end

  it "reports no worker gone while one is being started, and one whose start died" do
    starter = spawn("sleep", "60")
    Samagotchi::StartingMarker.mark(session.id, state_dir: tmpdir, pid: starter)
    expect(wait(owner_grace: 0.1, timeout: 0.6).status).to eq(:timeout)

    Process.kill("KILL", starter)
    Process.wait(starter)
    expect(wait(owner_grace: 0.1).status).to eq(:worker_gone)
  end

  it "counts the grace from the start's end, not from the wait's" do
    fresh = true
    allow(Samagotchi::StartingMarker).to receive(:fresh?) { fresh }
    ended = nil
    # sleep-ok: the start takes longer than the grace
    later(0.5) do
      fresh = false
      ended = described_class.monotonic
    end
    expect(wait(owner_grace: 0.3, timeout: 10).status).to eq(:worker_gone)
    expect(described_class.monotonic - ended).to be >= 0.25
  end

  it "reads the starting marker only with no owner (it looks at every poll)" do
    own_by_worker
    allow(Samagotchi::StartingMarker).to receive(:fresh?).and_call_original
    expect(wait(owner_grace: 0.1, timeout: 0.3).status).to eq(:timeout)
    expect(Samagotchi::StartingMarker).not_to have_received(:fresh?)
  end

  it "raises for a missing session" do
    expect { described_class.call("nope", state_dir: tmpdir, cursor: nil) }.to raise_error(ArgumentError)
  end
end
