# frozen_string_literal: true

require "fileutils"
require "json"

# The compatibility corpus's machine-wide stores beside `sessions/`
# (ReleaseTools.write_compat_corpus!), each by its one writer: stored
# approvals (Guardrails::Approvals#add). Every session's asks append to
# them, whichever chi runs it; spec/compat/readers_spec.rb reads them back.
# Random ids and times are pinned afterwards.
module CompatMachineStores
  SESSION_ID = "compat-session"
  STAMP = "2026-01-01T00:00:00Z"

  module_function

  # @return [Array<String>] approvals.json
  def write!(sessions_dir)
    require_relative "../../lib/samagotchi/guardrails"

    [write_approvals!(sessions_dir)]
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
end
