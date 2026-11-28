# frozen_string_literal: true

require "fileutils"
require "json"

require_relative "compat_wire"

# The compatibility corpus's machine-wide stores beside `sessions/`
# (ReleaseTools.write_compat_corpus!), each by its one writer: stored
# approvals (Guardrails::Approvals#add), System 1's judgments log beside them
# (SystemOne::Log), a saved run (SystemOne::Runs) and the context
# candidates' record (ContextCandidatesLog). Every session's asks append to
# them, whichever chi runs it; spec/compat/readers_spec.rb reads them back.
# Random ids and times are pinned afterwards.
module CompatMachineStores
  SESSION_ID = "compat-session"
  STAMP = "2026-01-01T00:00:00Z"
  # The corpus's three judgments of one call (git-push), each at or above
  # the 0.9 threshold: two allowed (the first's label names its card), the
  # third denied, so the rule's record has enough clean allows and is held
  # back only by the deny.
  JUDGMENTS = [["compat-judgment-1", 0.97, "allow_once", "compat-question"],
               ["compat-judgment-2", 0.96, "allow_once", nil],
               ["compat-judgment-3", 0.95, "deny", nil]].freeze
  # The repository (its common git dir) the judgments ran in.
  REPO = "/compat-fixture/.git"

  class Error < StandardError; end

  module_function

  # @return [Array<String>] approvals.json, judgments.jsonl, system_one/runs/
  #   (a folder) and context_candidates.jsonl
  # @raise [Error] a System 1 log names this machine (CompatWire.machine_path:
  #   the fixture's paths are /compat-fixture)
  def write!(sessions_dir, at)
    require_relative "../../lib/samagotchi/guardrails"
    require_relative "../../lib/samagotchi/system_one/log"
    require_relative "../../lib/samagotchi/system_one/runs"
    require_relative "../../lib/samagotchi/system_one/approval_question"
    require_relative "../../lib/samagotchi/context_candidates_log"
    require_relative "../../lib/samagotchi/context_judge"

    approvals = write_approvals!(sessions_dir)
    logs = [write_judgments!(sessions_dir), write_runs!(sessions_dir, at), write_candidates!(sessions_dir)]
    state_dir = File.dirname(sessions_dir)
    files = logs.flat_map do |path|
      path.end_with?("/") ? Dir.glob(File.join(path, "**", "*")).select { |file| File.file?(file) } : [path]
    end
    file, word = CompatWire.machine_path(state_dir, files.map { |path| path.delete_prefix("#{state_dir}/") })
    raise Error, "compatibility corpus: #{file} names this machine (#{word})" if file

    [approvals, *logs]
  end

  # A session approval of a command and a rule's, in /compat-fixture, in
  # the versioned store Approvals#add writes.
  # @return [String] approvals.json
  def write_approvals!(sessions_dir)
    store = Samagotchi::Guardrails::Approvals.new(dir: Samagotchi::Guardrails::Approvals.dir_for(sessions_dir))
    approval_verdicts.each { |scope, verdict| store.add(verdict, scope) }
    data = JSON.parse(File.read(store.path))
    data.fetch(Samagotchi::Guardrails::Approvals::COLLECTION).each { |entry| entry["created_at"] = STAMP }
    File.write(store.path, "#{JSON.pretty_generate(data)}\n")
    FileUtils.rm_f(File.join(File.dirname(store.path), "approvals.lock"))
    store.path
  end

  # The asks the corpus's approvals answer, by scope.
  # @return [Hash{String => Samagotchi::Guardrails::Verdict}]
  def approval_verdicts
    context = Samagotchi::Guardrails::Context.new(cwd: "/compat-fixture", session_id: SESSION_ID)
    asks = { "session" => ["git push origin main", "git-push"], "rule" => ["rm -rf build", "rm-recursive"] }
    asks.transform_values do |command, rule|
      call = { name: "execute", content: command }
      verdict = Samagotchi::Guardrails::Verdict.new(call: call).ask!("compatibility corpus", rule: rule, source: "config")
      verdict.context = context
      verdict.targets = Samagotchi::Guardrails::Targets.for(call, context)
      verdict
    end
  end

  # System 1's judgments and their labels (SystemOne::Log#judgment, #label),
  # the fields GuardrailWiring#system_one_judge writes.
  # @return [String] guardrails/judgments.jsonl
  def write_judgments!(sessions_dir)
    log = Samagotchi::SystemOne::Log.new(dir: Samagotchi::Guardrails::Approvals.dir_for(sessions_dir),
                                         warn: ->(reason) { raise Error, "compatibility corpus: #{reason}" })
    approval = { "rule" => "git-push", "tool" => "execute", "command" => "git push origin main" }
    JUDGMENTS.each do |id, p, answer, question_id|
      log.judgment(id: id, session_id: SESSION_ID, rule: "git-push", source: "config", tool: "execute",
                   **Samagotchi::SystemOne::ApprovalQuestion.call_fields(approval), repo_name: "compat-fixture",
                   repo: REPO, p: p, threshold: 0.9, model: "compat:model", latency_ms: 0, decision: "asked",
                   origin: "live")
      log.label(id, answer, question_id: question_id)
    end
    stamp_lines!(log.path)
    log.path
  end

  # One approval ask's saved run and its later lines (SystemOne::Runs:
  # #record as Recording saves it, #gates and #acted as GuardrailWiring
  # writes them, #label as ApprovalLabel does), stamped +at+.
  # @return [String] system_one/runs/ (a folder)
  def write_runs!(sessions_dir, at)
    store = Samagotchi::SystemOne::RunsStore.new(File.dirname(sessions_dir))
    runs = Samagotchi::SystemOne::Runs.new(store: store, clock: -> { at })
    judgment = Samagotchi::SystemOne::ApprovalQuestion::JUDGMENT
    id = "#{judgment}/compat-run"
    question = Samagotchi::SystemOne::ApprovalQuestion.question
    saved = [
      runs.record(id: id, judgment: judgment, questions: [question], session_id: SESSION_ID, origin: "live",
                  mode: "on", model: "compat:model", asked: true, latency_ms: 0,
                  state: { "rule" => "git-push", "tool" => "execute", "command" => "git push origin main",
                           "cwd" => "/compat-fixture" },
                  answers: { question.id => { "noul" => 0.97 } }),
      runs.gates(id, rule: "git-push", rule_listed: true, self_protect_refused: false, threshold: 0.9),
      runs.acted(id, "asked"),
      runs.label(id, "allow_once", by: "user", question: question.id)
    ]
    raise Error, "compatibility corpus: a saved run's line wasn't written" unless saved.all?

    "#{store.dir}/"
  end

  # A candidate's record (ContextCandidatesLog.event): proposed, judged
  # (the fields ContextJudge.ask writes), carded and — besides the stated
  # ask — a deferred one beside it, at a higher owner_prompts, so the
  # re-ask check reads both of the file's reads.
  # @return [String] context_candidates.jsonl
  def write_candidates!(sessions_dir)
    common = { session_id: SESSION_ID, name: "claude-inbox", state_dir: sessions_dir }
    judged = { run_id: "#{Samagotchi::ContextJudge::JUDGMENT}/compat-run", title: "Claude inbox", phase: "turn",
               owner_prompts: 1, p: 0.6, task_p: 0.9, stated: true, would: "offer", mode: "on", threshold: 0.8,
               offer_threshold: 0.5, host: "compat", model: "compat:model", conversation: ["compatibility corpus"] }
    # The re-ask at owner_prompts 4: asked again past the stated line's
    # re-ask window, and nothing was stated in it.
    deferred = { run_id: "#{Samagotchi::ContextJudge::JUDGMENT}/compat-run-2", title: "Claude inbox", phase: "turn",
                 owner_prompts: 4, p: 0.3, task_p: 0.2, stated: false, mode: "on", threshold: 0.8,
                 offer_threshold: 0.5, host: "compat", model: "compat:model", conversation: ["compatibility corpus"] }
    written = [
      Samagotchi::ContextCandidatesLog.event("proposed", **common, title: "Claude inbox", by: "compat"),
      Samagotchi::ContextCandidatesLog.event("judged", **common, **judged),
      Samagotchi::ContextCandidatesLog.event("carded", **common, p: 0.6),
      Samagotchi::ContextCandidatesLog.event("judged", **common, **deferred)
    ]
    raise Error, "compatibility corpus: a context candidate line wasn't written" unless written.all?

    path = Samagotchi::ContextCandidatesLog.path(sessions_dir)
    stamp_lines!(path)
    path
  end

  # Each line of a JSONL log stamped STAMP (its "at").
  def stamp_lines!(path)
    lines = File.readlines(path).map { |line| JSON.generate(JSON.parse(line).merge("at" => STAMP)) }
    File.write(path, lines.map { |line| "#{line}\n" }.join)
  end
end
