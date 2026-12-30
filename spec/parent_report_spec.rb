# frozen_string_literal: true

require "json"
require "spec_helper"
require "samagotchi/parent_report"
require "samagotchi/reply_wait"
require "samagotchi/session"
require "tmpdir"

# What a parent agent reads when chi's wait ends: chi send --wait and
# chi answer, as JSON or as text on stderr.
RSpec.describe Samagotchi::ParentReport do
  let(:id) { "297da360-0000-4000-8000-000000000001" }

  let(:question) do
    Samagotchi::PendingQuestion.new(id: "q1", question: "Which file should I read?", options: %w[README.md Gemfile], multi_select: false,
                                    allow_freeform: false, status: "pending", created_at: "2026-10-02T10:00:00.000+02:00")
  end

  let(:hook) do
    Samagotchi::PendingQuestion.new(id: "h1", question: "Push to main?", options: %w[Yes No], header: "deploy-guard", multi_select: false,
                                    allow_freeform: true, kind: "hook", hook: "deploy-guard", status: "pending")
  end

  # The A3 shape: a guardrail's ask, as Approval.payload makes it and the
  # session file keeps it.
  let(:approval) do
    Samagotchi::PendingQuestion.new(id: "a1", question: "execute: echo SPIKE_APPROVED\n  in /w (not in a repo)\n  why: spike approval (rule spike-ask, config)",
                                    options: ["Allow once", "Allow this call for the session", "Allow this call in this directory",
                                              "Allow rule spike-ask in this directory", "Deny"],
                                    header: "Approve tool call?", multi_select: false, allow_freeform: true, kind: "approval",
                                    approval: { "tool" => "execute", "command" => "echo SPIKE_APPROVED", "cwd" => "/w", "rule" => "spike-ask",
                                                "source" => "config", "reason" => "spike approval", "scopes" => %w[once session repo rule],
                                                "preview" => { "diff" => "x" } },
                                    status: "pending")
  end

  # This process's guardrails.parent_answers, which the guidance follows.
  def strategy(name)
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return(name)
  end

  def json(result, timeout: nil)
    JSON.parse(described_class.json_line(result, session_id: id, timeout: timeout))
  end

  it "reports a reply as answered, exit 0" do
    result = Samagotchi::ReplyWait::Result.new(status: :done, text: "Read the file you picked. **Done**.", file: "x.txt")
    expect(json(result)).to eq("status" => "answered", "session_id" => id, "text" => "Read the file you picked. **Done**.")
    expect(described_class.exit_status(result)).to eq(0)
  end

  it "reports the model's question in full with the command that answers it, exit 3" do
    result = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: question)
    expect(json(result)).to eq(
      "status" => "question", "session_id" => id,
      "question" => { "id" => "q1", "kind" => "question", "text" => "Which file should I read?",
                      "options" => %w[README.md Gemfile], "multi_select" => false, "allow_freeform" => false },
      "answer_with" => "chi answer #{id} --question q1 --option N"
    )
    expect(described_class.exit_status(result)).to eq(3)
  end

  # A participant's wait through chi web (chi --remote send --wait --turn T
  # with a participant's token): the owner's question or Continue offer
  # their turn waits on is the owner's, so nothing of it comes back.
  it "reports a participant's turn waiting for the session's owner, with the wait-again command, exit 3" do
    result = Samagotchi::ReplyWait::Result.new(status: :waiting_for_owner, turn_id: "e-1")
    via = Samagotchi::ChiInvocation.new(remote: "studio")
    expect(JSON.parse(described_class.json_line(result, session_id: id, via: via))).to eq(
      "status" => "waiting_for_owner", "session_id" => id, "turn_id" => "e-1",
      "detail" => "waiting for the session's owner: chi --remote studio send --wait --turn e-1 #{id}"
    )
    expect(described_class.exit_status(result)).to eq(3)
    stderr = StringIO.new
    described_class.report(result, session_id: id, stdout: StringIO.new, stderr: stderr, command: "chi send", via: via)
    expect(stderr.string).to eq("chi send: waiting for the session's owner: chi --remote studio send --wait --turn e-1 #{id}\n")
  end

  it "includes the waited-for turn id on every JSON result when it is known" do
    [
      Samagotchi::ReplyWait::Result.new(status: :timeout, turn_id: "turn-1"),
      Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: question, turn_id: "turn-1"),
      Samagotchi::ReplyWait::Result.new(status: :done, text: "done", turn_id: "turn-1"),
      Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "failed", turn_id: "turn-1")
    ].each do |result|
      expect(json(result)).to include("turn_id" => "turn-1")
    end
  end

  it "keeps a hook's kind and header" do
    report = json(Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: hook))
    expect(report["question"]).to include("kind" => "hook", "header" => "deploy-guard", "allow_freeform" => true)
  end

  it "reports an approval with what it would run and its scopes, not the card's preview" do
    report = json(Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: approval))
    expect(report["answer_with"]).to eq("chi answer #{id} --question a1 --option Deny --text WHY")
    expect(report["question"]).to include("kind" => "approval", "header" => "Approve tool call?")
    expect(report["question"]["approval"]).to eq(
      "tool" => "execute", "command" => "echo SPIKE_APPROVED", "cwd" => "/w", "rule" => "spike-ask",
      "source" => "config", "reason" => "spike approval", "scopes" => %w[once session repo rule]
    )
  end

  it "says how to continue a turn that ran out of steps only where a parent may (not under hard)" do
    exhausted = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "exhausted", limit: 100)
    strategy("hard")
    expect(described_class.detail(exhausted, session_id: id)).to eq(
      "the turn ran out of iterations (100 steps) before it answered; continuing it is up to your user " \
      "(guardrails.parent_answers: hard), a message drops it; chi --attach #{id} shows it"
    )
  end

  it "maps every other end to its status and a detail line, exit 4 only while it still runs, 0 for a Stop carried out" do
    strategy("soft")
    cases = {
      Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "failed", text: "boom") => ["failed", "the turn failed: boom; chi --attach #{id} shows it", 1],
      Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "canceled") => ["canceled", "the turn was canceled; chi --attach #{id} shows it", 1],
      Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "completed") => ["no_answer", "the turn ended with no visible answer; chi --attach #{id} shows it", 1],
      Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "exhausted", limit: 100) =>
        ["limit", "the turn ran out of iterations (100 steps) before it answered; chi send #{id} -m '/continue yes' continues it, " \
                  "a message drops it; chi --attach #{id} shows it", 1],
      Samagotchi::ReplyWait::Result.new(status: :no_reply) => ["no_answer", "the turn ended without a reply (canceled, failed or empty); chi --attach #{id} shows it", 1],
      Samagotchi::ReplyWait::Result.new(status: :error, text: "no model") => ["error", "the worker failed: no model; chi --attach #{id} shows what happened", 1],
      Samagotchi::ReplyWait::Result.new(status: :worker_gone) => ["worker_gone", "the worker is gone; chi --attach #{id} shows what happened", 1],
      Samagotchi::ReplyWait::Result.new(status: :stopped) => ["stopped", "the session was stopped (chi sessions stop)", 1],
      Samagotchi::ReplyWait::Result.new(status: :timeout) => ["running", "still running after 2.5 s: chi send --wait #{id} waits again; chi --attach #{id} shows it", 4]
    }
    cases[Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "not_continued")] =
      ["not_continued", "the turn was not continued (Stop); its work so far stays; chi --attach #{id} shows it", 0]
    cases[Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "removed")] =
      ["removed", "the queued message was removed before it ran; no turn ran for it; chi --attach #{id} shows it", 1]
    cases.each do |result, (status, detail, code)|
      expect(json(result, timeout: 2.5)).to eq("status" => status, "session_id" => id, "detail" => detail)
      expect(described_class.exit_status(result)).to eq(code)
    end
  end

  it "says that a failed worker's message is kept, must not be sent again, and what starts it and waits for it" do
    kept = Samagotchi::ReplyWait::Result.new(status: :error, text: "boom", turn_id: "t1", message_kept: true)
    expect(json(kept)).to eq(
      "status" => "error", "session_id" => id, "turn_id" => "t1", "message_kept" => true,
      "detail" => "the worker failed: boom; the message is kept and runs at the session's next start, so don't send it again: " \
                  "chi --resume #{id} starts it; then chi send --wait --turn t1 #{id} waits for its answer; " \
                  "chi --attach #{id} shows what happened"
    )
    expect(described_class.exit_status(kept)).to eq(1)
    gone = Samagotchi::ReplyWait::Result.new(status: :worker_gone, message_kept: true)
    expect(json(gone)).to include(
      "status" => "worker_gone", "message_kept" => true,
      "detail" => "the worker is gone; the message is kept and runs at the session's next start, so don't send it again: " \
                  "chi --resume #{id} starts it; chi --attach #{id} shows what happened"
    )
  end

  # A participant's queued turn the worker refused (its settled record; chi
  # web's participant wait sends the reason and no outcome): refused, exit 1.
  it "words a revoked participant turn as either end of their link (the worker's \"revoked\" is both)" do
    expect(Samagotchi::ParticipantMessages::TOKEN_ENDED).to eq("this link was revoked or expired")
  end

  it "reads a refused participant turn as refused, with its reason, from either wait" do
    {
      "revoked" => Samagotchi::ParticipantMessages::TOKEN_ENDED,
      "cap_reached" => Samagotchi::ParticipantMessages::CAP_REACHED
    }.each do |reason, words|
      [{ outcome: "canceled" }, {}].each do |outcome|
        result = Samagotchi::ReplyWait::Result.new(status: :no_reply, cancel_reason: reason, **outcome)
        expect(json(result)).to eq("status" => "refused", "session_id" => id, "cancel_reason" => reason,
                                   "detail" => "the turn was refused (#{words}); no turn ran for it; chi --attach #{id} shows it")
        expect(described_class.exit_status(result)).to eq(1)
      end
    end
    other = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "canceled", cancel_reason: "user")
    expect(described_class.status(other)).to eq("canceled")
  end

  it "names the running turn's wait in the JSON's still-running detail when its id is known" do
    running = Samagotchi::ReplyWait::Result.new(status: :timeout, turn_id: "t1")
    expect(json(running, timeout: 2.5)).to eq("status" => "running", "session_id" => id, "turn_id" => "t1",
                                              "detail" => "still running after 2.5 s: chi send --wait --turn t1 #{id}")
  end

  it "says why a turn stopped when it is known: a failure's error_kind and retryable, a cancel's reason and stopper" do
    failed = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "failed", text: "out of credits on host or: x",
                                               error_kind: "credits", retryable: false)
    expect(json(failed)).to eq("status" => "failed", "session_id" => id, "error_kind" => "credits", "retryable" => false,
                               "detail" => "the turn failed: out of credits on host or: x; chi --attach #{id} shows it")

    canceled = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "canceled", cancel_reason: "hook",
                                                 stopped_by: "loop-guard")
    expect(json(canceled)).to eq("status" => "canceled", "session_id" => id, "cancel_reason" => "hook", "stopped_by" => "loop-guard",
                                 "detail" => "the turn was canceled: stopped by loop-guard; chi --attach #{id} shows it")

    by_user = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "canceled", cancel_reason: "user")
    expect(json(by_user).keys).to eq(%w[status session_id cancel_reason detail])
    expect(described_class.no_reply_line(by_user)).to eq("the turn was canceled")
    # An older worker says a hook did it, not which.
    unnamed = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "canceled", cancel_reason: "hook", stopped_by: "")
    expect(described_class.no_reply_line(unnamed)).to eq("the turn was canceled")
  end

  it "says a file-delivered command's outcome as the command's (no turn ran), its exit code as a turn's" do
    command = ->(**fields) { Samagotchi::ReplyWait::Result.new(status: :no_reply, origin: "command", **fields) }
    {
      command.call(outcome: "completed") => ["no_answer", "the command ran (no turn)"],
      command.call(outcome: "failed") => ["failed", "the command failed"],
      command.call(outcome: "canceled", cancel_reason: "busy") => ["canceled", "the command was refused (busy)"],
      command.call(outcome: "canceled", cancel_reason: "dropped") => ["canceled", "the command was refused (dropped)"]
    }.each do |result, (status, line)|
      turn = Samagotchi::ReplyWait::Result.new(**result.to_h, origin: nil)
      expect(json(result)).to include("status" => status, "detail" => "#{line}; chi --attach #{id} shows it")
      expect(described_class.exit_status(result)).to eq(described_class.exit_status(turn))
    end
  end

  it "says a failed turn's work stayed, with its steps (kept_steps), in the detail and the report" do
    kept = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "failed", text: "out of credits on host or: x",
                                             error_kind: "credits", retryable: false, kept_steps: 3)
    expect(json(kept)).to eq("status" => "failed", "session_id" => id, "error_kind" => "credits", "retryable" => false,
                             "kept_steps" => 3,
                             "detail" => "the turn failed after 3 tool steps: out of credits on host or: x; its work so far stays; " \
                                         "chi --attach #{id} shows it")
    one = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "failed", kept_steps: 1)
    expect(described_class.no_reply_line(one, id)).to eq("the turn failed after 1 tool step; its work so far stays")
  end

  it "says a waiting approval is the user's to allow (standard, hard), a question where to open it" do
    strategy("standard")
    approval_wait = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: approval)
    expect(described_class.detail(approval_wait, session_id: id))
      .to eq("waiting for an approval: execute: echo SPIKE_APPROVED; deny it, and tell your user")
    question_wait = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: question)
    expect(described_class.detail(question_wait, session_id: id))
      .to eq("waiting for an answer: Which file should I read?; open it: chi --attach #{id} or the web")
  end

  it "says a parent may Allow once under soft (the default), never a wider scope" do
    strategy("soft")
    approval_wait = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: approval)
    expect(described_class.detail(approval_wait, session_id: id))
      .to eq("waiting for an approval: execute: echo SPIKE_APPROVED; Allow once is yours to give " \
             "(guardrails.parent_answers: soft); anything wider is up to your user: deny it, and tell your user")
    expect(json(approval_wait)["question"]).to include("allowed_options" => ["Allow once", "Deny"])
    text = described_class.question_text(approval, session_id: id)
    expect(text).to include("  allow: chi answer #{id} --question a1 --option \"Allow once\"\n")
    expect(text).to include("  deny: chi answer #{id} --question a1 --option Deny --text WHY\n")
    expect(text).not_to include("allowing it is up to your user")
  end

  it "offers no allow on an approval only the user may give, whatever the strategy" do
    strategy("soft")
    text = described_class.question_text(approval.with(user_only: true), session_id: id)
    expect(text).to include("allowing it is up to your user: deny it, and tell your user")
    expect(text).not_to include("allow: ")
  end

  it "names only the options a parent may pick on a tagged plugin question" do
    strategy("hard")
    tagged = hook.with(options: %w[Continue Stop], effects: %w[spend deny])
    expect(described_class.question(tagged)).to include(allowed_options: %w[Stop])
    expect(described_class.answer_with(id, described_class.question(tagged))).to eq("chi answer #{id} --question h1 --option Stop")
    expect(described_class.question_text(tagged, session_id: id))
      .to include("  a parent may pick Stop; the others are up to your user\n")
    strategy("standard")
    expect(described_class.question(tagged)).not_to have_key(:allowed_options)
  end

  describe "a step-limit question (kind continue)" do
    let(:limit_question) do
      Samagotchi::PendingQuestion.new(id: "c1", kind: "continue", header: "Step limit", question: "The turn ran out of iterations (100 steps) before it answered. Continue it?\nPrompt: fix it",
                                      options: %w[Continue Stop], multi_select: false, allow_freeform: true, limit: 100, status: "pending")
    end
    let(:wait) { Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: limit_question) }

    it "reports it with its limit, answered with Continue (exit 3)" do
      report = json(wait)
      expect(report).to include("status" => "question", "answer_with" => "chi answer #{id} --question c1 --option Continue")
      expect(report["question"]).to include("kind" => "continue", "limit" => 100, "options" => %w[Continue Stop])
      expect(described_class.exit_status(wait)).to eq(3)
    end

    it "says a parent may only stop it under hard, answered with Stop" do
      strategy("hard")
      expect(json(wait)).to include("answer_with" => "chi answer #{id} --question c1 --option Stop --text WHY")
      text = described_class.question_text(limit_question, session_id: id)
      expect(text).to include("continuing it is up to your user (guardrails.parent_answers: hard)")
      expect(text).not_to include("--option Continue")
      expect(described_class.detail(wait, session_id: id)).to include("a parent may only stop it here")
    end

    it "spells out Continue, Stop with a reason, and that a message drops it" do
      text = described_class.question_text(limit_question, session_id: id)
      expect(text).to include("waiting for an answer (continue): Step limit")
      expect(text).to include("  continue: chi answer #{id} --question c1 --option Continue\n")
      expect(text).to include("  stop: chi answer #{id} --question c1 --option Stop --text WHY")
      expect(text).to include("a message instead (chi send #{id} -m …) drops it and starts a new turn")
    end
  end

  # P3: the guidance follows the waited-for session's effective level
  # (config.yml tightened by its own parent_answers), as the checks do.
  describe "a session's own, stricter parent_answers (strategy:)" do
    let(:limit_question) do
      Samagotchi::PendingQuestion.new(id: "c1", kind: "continue", question: "Continue it?", options: %w[Continue Stop],
                                      multi_select: false, allow_freeform: true, limit: 100, status: "pending")
    end
    let(:hard) { Samagotchi::Guardrails::ParentPolicy.effective("hard") }

    before { strategy("soft") }

    it "offers no Allow once and no Continue under it, naming the session" do
      approval_wait = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: approval)
      expect(described_class.detail(approval_wait, session_id: id, strategy: hard))
        .to eq("waiting for an approval: execute: echo SPIKE_APPROVED; deny it, and tell your user")
      expect(described_class.question(approval, strategy: hard)).to include(allowed_options: ["Deny"])
      expect(described_class.approval_advice(described_class.question(approval, strategy: hard))).to eq("deny it, and tell your user")
      expect(JSON.parse(described_class.json_line(approval_wait, session_id: id, strategy: hard))["question"])
        .to include("allowed_options" => ["Deny"])

      limit_wait = Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: limit_question)
      q = described_class.question(limit_question, strategy: hard)
      expect(described_class.answer_with(id, q)).to eq("chi answer #{id} --question c1 --option Stop --text WHY")
      expect(described_class.may_continue?(limit_question, strategy: hard)).to be(false)
      expect(described_class.detail(limit_wait, session_id: id, strategy: hard))
        .to include("a parent may only stop it here (parent_answers: hard (this session))")
      expect(described_class.question_text(limit_question, session_id: id, strategy: hard))
        .to include("continuing it is up to your user (parent_answers: hard (this session))")
      exhausted = Samagotchi::ReplyWait::Result.new(status: :no_reply, outcome: "exhausted", limit: 100)
      expect(described_class.no_reply_line(exhausted, id, strategy: hard))
        .to include("continuing it is up to your user (parent_answers: hard (this session))")
    end

    it "reads it from the session file (strategy_for); no such session is config.yml's" do
      dir = Dir.mktmpdir("parent-report")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w",
                                                setup: Samagotchi::SessionSetup.new(parent_answers: "standard"))
      session.save(state_dir: dir)
      expect(described_class.strategy_for(session.id, state_dir: dir).name).to eq("standard")
      expect(described_class.strategy_for(id, state_dir: dir)).to equal(Samagotchi::Guardrails::ParentPolicy.current)
    ensure
      FileUtils.rm_rf(dir)
    end

    it "reads a session file it can't parse as hard, never config.yml's looser level" do
      dir = Dir.mktmpdir("parent-report")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w")
      session.save(state_dir: dir)
      path = File.join(dir, "#{session.id}.json")
      hard = Samagotchi::Guardrails::ParentPolicy.strategy("hard")

      File.write(path, "{ not json")
      expect(described_class.strategy_for(session.id, state_dir: dir)).to eq(hard)
      File.write(path, JSON.generate({ "id" => session.id }))
      expect(described_class.strategy_for(session.id, state_dir: dir)).to eq(hard)
      File.write(path, "[]")
      expect(described_class.strategy_for(session.id, state_dir: dir)).to eq(hard)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  describe ".question_text" do
    before { strategy("standard") }

    it "lists the question, its numbered options and the commands that answer it" do
      expect(described_class.question_text(question, session_id: id)).to eq(<<~TEXT)
        waiting for an answer (question): Which file should I read?
            1. README.md
            2. Gemfile
          answer: chi answer #{id} --question q1 --option N
          or open it: chi --attach #{id} or the web
      TEXT
    end

    it "shows an approval's header and its whole text, and says free text is allowed" do
      expect(described_class.question_text(approval, session_id: id)).to eq(<<~TEXT)
        waiting for an answer (approval): Approve tool call?
          execute: echo SPIKE_APPROVED
            in /w (not in a repo)
            why: spike approval (rule spike-ask, config)
            1. Allow once
            2. Allow this call for the session
            3. Allow this call in this directory
            4. Allow rule spike-ask in this directory
            5. Deny
          allowing it is up to your user: deny it, and tell your user
          deny: chi answer #{id} --question a1 --option Deny --text WHY
          or leave it open: tell your user it waits in chi web (session #{id[0, 8]}); chi send --wait --format json #{id} waits until they answer
      TEXT
    end

    it "says a multi-select question takes more than one --option" do
      text = described_class.question_text(question.with(multi_select: true), session_id: id)
      expect(text).to include("  more than one allowed: repeat --option\n")
    end
  end

  describe "through a remote (via: chi --remote NAME)" do
    let(:via) { Samagotchi::ChiInvocation.new(remote: "studio") }

    it "spells every command it prints with --remote NAME, an attach too, and names the remote's chi web" do
      strategy("soft")
      text = described_class.question_text(approval, session_id: id, via: via)
      expect(text).to include("  allow: chi --remote studio answer #{id} --question a1 --option \"Allow once\"\n")
      expect(text).to include("  deny: chi --remote studio answer #{id} --question a1 --option Deny --text WHY\n")
      expect(text).to include("tell your user it waits in chi web on studio (session #{id[0, 8]}); " \
                              "chi --remote studio send --wait --format json #{id} waits until they answer")
      expect(described_class.question_text(question, session_id: id, via: via))
        .to include("  or open it: chi --remote studio --attach #{id} or chi web on studio\n")
      expect(described_class.detail(Samagotchi::ReplyWait::Result.new(status: :worker_gone), session_id: id, via: via))
        .to eq("the worker is gone; chi --remote studio --attach #{id} shows what happened")
      expect(described_class.detail(Samagotchi::ReplyWait::Result.new(status: :timeout), session_id: id, turn_id: "t1", via: via))
        .to eq("still running: chi --remote studio send --wait --turn t1 #{id}")
      expect(described_class.detail(Samagotchi::ReplyWait::Result.new(status: :timeout), session_id: id, via: via))
        .to eq("still running: chi --remote studio send --wait #{id} waits again; chi --remote studio --attach #{id} shows it")
    end
  end
end
