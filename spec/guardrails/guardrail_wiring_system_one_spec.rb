# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/guardrail_wiring"
require "samagotchi/system_one"
require_relative "../support/engine_turn_context"
require "samagotchi/chi_home"

RSpec.describe "GuardrailWiring: System 1 on an approval (audit)" do
  S1 = Samagotchi::SystemOne

  let(:base) { File.realpath(Dir.mktmpdir("system-one-wiring")) }
  let(:state_dir) { File.join(base, "sessions") }
  let(:log_path) { File.join(base, "guardrails", "judgments.jsonl") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: base).tap { |s| s.title = "work on P2a" }
  end
  let(:judge) { S1::FakeBackend.new { |_state, questions| questions.to_h { |question| [question.id, S1::Answer.new(id: question.id, type: :noul, noul: 0.97)] } } }
  let(:client) { S1::Client.new(backend: judge, mode: "audit", host: "splash", model: "judge-model") }
  let(:answer) { Samagotchi::QuestionAnswer.new(id: "q1", selected: ["Allow once"], selected_indices: [0]) }

  after { FileUtils.rm_rf(base) }

  def wiring(system_one: client, ask: ->(_payload) { answer }, cancelled: -> { false })
    # As the desk's: an answer carries its question's id.
    own = lambda { |payload|
      @asked_id = payload[:id]
      given = ask.call(payload)
      given.is_a?(Samagotchi::QuestionAnswer) ? given.with(id: payload[:id]) : given
    }
    Samagotchi::GuardrailWiring.new(scratch: false, tools: -> {}, session: -> { session },
                                    cancelled: cancelled, ask: own,
                                    system_one: -> { system_one }, cancel_controller: -> {}).tap do |w|
      w.state_dir = state_dir
      w.interface = :worker
    end
  end

  def verdict_for(call = { name: "execute", content: "git push origin main" }, rule: "git-push", scopes: %w[once repo])
    verdict = Samagotchi::Guardrails::Verdict.new(call: call)
    verdict.ask!("pushes commits", rule: rule, source: "config", scopes: scopes)
    verdict.context = Samagotchi::Guardrails::Context.new(cwd: base, session_id: session.id)
    verdict.targets = Samagotchi::Guardrails::Targets.for(verdict.call, verdict.context)
    verdict
  end

  def log_lines = File.exist?(log_path) ? File.readlines(log_path).map { |line| JSON.parse(line) } : []

  describe "a rule whose record goes by repository (on mode)" do
    let(:client) { S1::Client.new(backend: judge, mode: "on", host: "splash", model: "judge-model") }
    let(:asked) { [] }
    let(:ask) do
      lambda { |payload|
        asked << payload
        answer
      }
    end
    let(:repo_a) { File.join(base, "a").tap { |d| system("git", "init", "-q", d) } }
    let(:repo_b) { File.join(base, "b").tap { |d| system("git", "init", "-q", d) } }
    let(:log) { S1::Log.new(dir: File.join(base, "guardrails")) }

    before do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.system_one.rules").and_return("git-merge|git-push")
    end

    # A real common git dir, as Targets#repo reports it.
    def common_dir(repo)
      File.realpath(File.join(repo, IO.popen(["git", "-C", repo, "rev-parse", "--git-common-dir"], &:read).strip))
    end

    def earn(rule, repo)
      5.times do
        log.label(log.judgment(rule: rule, tool: "execute", p: 0.97, decision: "asked", origin: "live", repo: repo,
                               model: "judge-model"), "allow_once")
      end
    end

    def verdict_in(dir, rule:)
      verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute", content: "git merge y" })
      verdict.ask!("merges", rule: rule, source: "config", scopes: %w[once rule])
      verdict.context = Samagotchi::Guardrails::Context.new(cwd: dir, session_id: session.id, git: Samagotchi::Guardrails::GitInfo.new)
      verdict.targets = Samagotchi::Guardrails::Targets.for(verdict.call, verdict.context)
      verdict
    end

    it "auto-allows where the record was earned, and asks in another repo" do
      earn("git-merge", common_dir(repo_a))
      expect(wiring(ask: ask).request_approval(verdict_in(repo_a, rule: "git-merge")).decided_by).to eq("system one")
      expect(asked).to eq([])
      expect(wiring(ask: ask).request_approval(verdict_in(repo_b, rule: "git-merge")).decided_by).to eq("user")
      expect(asked.size).to eq(1)
    end

    it "writes the repo on the judgment line" do
      earn("git-merge", common_dir(repo_a))
      wiring(ask: ask).request_approval(verdict_in(repo_b, rule: "git-merge"))
      expect(log.entries.last).to include("repo" => common_dir(repo_b), "decision" => "asked")
    end

    it "never qualifies outside a repository, whatever the record" do
      earn("git-merge", nil)
      outside = File.join(base, "plain").tap { |d| FileUtils.mkdir_p(d) }
      expect(wiring(ask: ask).request_approval(verdict_in(outside, rule: "git-merge")).decided_by).to eq("user")
    end

    it "leaves the other rules on one record" do
      earn("git-push", common_dir(repo_a))
      expect(wiring(ask: ask).request_approval(verdict_in(repo_b, rule: "git-push")).decided_by).to eq("system one")
    end
  end

  it "asks the user anyway and settles exactly as they answered" do
    w = wiring
    verdict = w.request_approval(verdict_for)
    expect(verdict).to be_allow
    expect(verdict.scope).to eq("once")
    expect(verdict.decided_by).to eq("user")

    lines = log_lines
    expect(lines.map { |line| line["kind"] }).to eq(%w[judgment label])
    expect(lines[0]).to include("id", "at", "rule" => "git-push", "source" => "config", "tool" => "execute",
                                "call" => "git push origin main", "p" => 0.97, "threshold" => 0.8,
                                "model" => "judge-model", "decision" => "audit", "origin" => "live")
    expect(lines[0]["session_id"]).to eq(session.id)
    expect(lines[0]["repo_name"]).to be_nil
    expect(lines[0]["call_digest"]).to eq(Digest::SHA256.hexdigest("git push origin main"))
    expect(lines[0]["latency_ms"]).to be_a(Integer)
    expect(lines[1]).to include("kind" => "label", "id" => lines[0]["id"], "answer" => "allow_once")
    # The card's id: the judgment was written before the card existed, and
    # `chi guardrails replay` skips the ask by it.
    expect(@asked_id).to match(/\A\h{8}-/)
    expect(lines[1]["question_id"]).to eq(@asked_id)
  end

  it "denies on an answer to another question, whatever it picked, and labels it none" do
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    w = wiring
    w.instance_variable_set(:@ask, ->(_) { answer })
    verdict = w.request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(verdict.scope).to be_nil
    expect(log_lines.last).to include("kind" => "label", "answer" => "none")
    expect(Samagotchi::Log).to have_received(:warn).with(:guardrails, "approval_answer_mismatch", hash_including(answer_id: "q1"))
  end

  describe "the judge a line names, with system_one.model: served" do
    # A backend that tells what HttpBackend tells: +told+ in order, then the
    # answer; no +told+: it fails before it knows a model.
    def telling(*told)
      backend = Object.new
      backend.define_singleton_method(:ask) do |questions:, observer: nil, **|
        raise S1::BackendError, "splash: couldn't list its models" if told.empty?

        told.each { |facts| observer&.call(**facts) }
        questions.to_h { |question| [question.id, S1::Answer.new(id: question.id, type: :noul, noul: 0.97)] }
      end
      S1::Client.new(backend: backend, mode: "audit", host: "splash", model: "served")
    end

    it "is the one that answered, after a swap too, with the configured word beside it" do
      wiring(system_one: telling({ model: "q4" }, { model: "q8" })).request_approval(verdict_for)
      expect(log_lines.first).to include("model" => "q8", "model_configured" => "served")
      expect(log_lines.first).not_to include("model_asked", "model_unknown")

      wiring(system_one: telling({ model: "q4" }, { served_model: "q4-long" })).request_approval(verdict_for)
      expect(log_lines[2]).to include("model" => "q4-long", "model_asked" => "q4", "model_configured" => "served")
    end

    it "is unknown when nothing named one" do
      allow(Samagotchi::Log).to receive(:warn)
      wiring(system_one: telling).request_approval(verdict_for)
      expect(log_lines.first).to include("model" => nil, "p" => nil, "model_configured" => "served", "model_unknown" => true)
    end
  end

  it "labels a wider scope allow_wide and a declined call deny" do
    wide = wiring(ask: ->(_) { Samagotchi::QuestionAnswer.new(id: "q1", selected: ["Allow this call in this repo (#{base})"], selected_indices: [1]) })
    verdict = wide.request_approval(verdict_for)
    expect([verdict.decision, verdict.scope]).to eq([:allow, "repo"])
    expect(log_lines.last["answer"]).to eq("allow_wide")

    refused = wiring(ask: ->(_) { Samagotchi::QuestionAnswer.new(id: "q1", selected: ["Deny"], selected_indices: [2], freeform: "not now") })
    verdict = refused.request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(log_lines.last["answer"]).to eq("deny")
  end

  it "gives the card its turn's limit: none in a person's turn or outside one" do
    asked = []
    w = wiring(ask: ->(payload) { (asked << payload) && nil })
    turn = Samagotchi::TurnContext.none(session: session)
    [turn.with(unattended: true), turn, nil].each { |one| w.request_approval(verdict_for, one) }
    expect(asked.map { |payload| payload[:closes_after] }).to eq([30, nil, nil])
  end

  it "labels a card that closed unanswered none: nobody said what they think of it" do
    closed = wiring(ask: ->(_) { { error: "cancelled", reason: Samagotchi::UnansweredLimit::REASON, id: "q1" } })
    verdict = closed.request_approval(verdict_for)
    expect([verdict.decision, verdict.decided_by]).to eq([:deny, "no one"])
    expect(log_lines.map { |line| line["kind"] }).to eq(%w[judgment label])
    expect(log_lines.last["answer"]).to eq("none")
    expect(log_lines.last).not_to have_key("question_id")
  end

  it "labels a cancelled ask none" do
    cancelled = wiring(ask: ->(_) {})
    verdict = cancelled.request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(log_lines.map { |line| line["kind"] }).to eq(%w[judgment label])
    expect(log_lines.last["answer"]).to eq("none")
    expect(log_lines.last).not_to have_key("question_id")
  end

  it "writes no label for a parent agent's allow, since that is not the user" do
    parent = wiring(ask: ->(_) { Samagotchi::QuestionAnswer.new(id: "q1", selected: ["Allow once"], selected_indices: [0], by: "parent_agent") })
    verdict = parent.request_approval(verdict_for)
    expect(verdict).to be_allow
    kinds = log_lines.map { |line| line["kind"] }
    expect(kinds).to eq(["judgment"])
    expect(log_lines.last["answer"]).to be_nil
  end

  it "judges nothing for a participant's turn" do
    w = wiring
    turn = wiring_turn_context(w, { client_id: "participant:p_0123abcd", author: "p_0123abcd" }, session: session)
    verdict = w.request_approval(verdict_for, turn)
    expect(verdict).to be_allow
    expect(File.exist?(log_path)).to be false
  end

  it "asks the owner about a participant's pair turn call, naming them, once only, never auto-allowed in on mode" do
    on = S1::Client.new(backend: judge, mode: "on", host: "splash", model: "judge-model")
    asked = []
    w = Samagotchi::GuardrailWiring.new(scratch: false, tools: -> {}, session: -> { session },
                                        cancelled: -> { false },
                                        ask: lambda { |payload|
                                          asked << payload
                                          answer.with(id: payload[:id])
                                        },
                                        system_one: -> { on }, cancel_controller: -> {},
                                        participant: lambda { |author|
                                          participant_entry("Sam") if author == "p:p_0123abcd"
                                        })
    w.state_dir = state_dir
    w.interface = :worker
    turn = wiring_turn_context(w, { client_id: "participant:p_0123abcd", author: "p:p_0123abcd" }, session: session)
    expect(turn.participant_mode).to eq(:pair)
    expect(on).not_to receive(:ask)

    verdict = w.request_approval(verdict_for(scopes: %w[once session repo rule]), turn)

    expect(asked.size).to eq(1)
    payload = asked.first
    expect(payload[:approval]).to include(author: "p:p_0123abcd", author_name: "Sam", scopes: ["once"])
    expect(payload[:options]).to eq(["Allow once", "Deny"])
    expect(payload[:header]).to eq("Sam's turn asks: approve tool call?")
    expect(payload[:question]).to end_with("\n  asked by: Sam's turn (a participant, not you); Allow once only")
    expect([verdict.decision, verdict.scope, verdict.decided_by]).to eq([:allow, "once", "user"])
    expect(File.exist?(log_path)).to be false
  end

  it "keeps the owner's own asks unnamed with their wider scopes" do
    asked = []
    w = wiring(ask: lambda { |payload|
      asked << payload
      answer
    })
    w.request_approval(verdict_for(scopes: %w[once repo]))
    expect(asked.first[:approval]).not_to include(:author, :author_name)
    expect(asked.first[:approval][:scopes]).to eq(%w[once repo])
    expect(asked.first[:header]).to eq("Approve tool call?")
  end

  it "judges nothing when there is no client (mode off), and still asks" do
    w = wiring(system_one: nil)
    verdict = w.request_approval(verdict_for)
    expect(verdict).to be_allow
    expect(File.exist?(log_path)).to be false
  end

  it "judges nothing in a non-interactive run: there is no one to ask" do
    w = wiring
    w.interface = :non_interactive
    verdict = w.request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(File.exist?(log_path)).to be false
  end

  it "logs p nil when the judgment fails, and still asks the user" do
    allow(Samagotchi::Log).to receive(:warn)
    w = wiring(system_one: S1::Client.new(backend: S1::FakeBackend.new(failing: true, error: "the judge is asleep"), mode: "audit", host: "splash"))
    verdict = w.request_approval(verdict_for)
    expect(verdict).to be_allow
    expect(Samagotchi::Log).to have_received(:warn).with(:guardrails, "system_one_failed", hash_including(echo: /the judge is asleep/))
    judgment = log_lines.first
    expect(judgment["p"]).to be_nil
    expect(log_lines.last["answer"]).to eq("allow_once")
  end

  describe "a turn stopped while the judge is asked" do
    it "opens no card when the cancel reaches the judge call, and logs no failed judgment" do
      stopped = false
      judge = Object.new
      judge.define_singleton_method(:ask) do |state:, questions:, cancel_controller: nil, observer: nil|
        stopped = true
        raise Samagotchi::LLM::RequestCancelled, "user"
      end
      asked = []
      allow(Samagotchi::Log).to receive(:warn)
      w = wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash"),
                 ask: ->(payload) { asked << payload; answer }, cancelled: -> { stopped })
      verdict = w.request_approval(verdict_for)
      expect(asked).to be_empty
      expect(verdict).to be_deny
      expect(verdict.decided_by).to eq("core")
      expect(verdict.deny_text).to include("The turn was stopped before the user was asked.")
      expect(log_lines).to be_empty
      expect(Samagotchi::Log).not_to have_received(:warn)
    end

    it "opens no card when the turn stopped as the judgment came back" do
      stopped = false
      judge = S1::FakeBackend.new do |_state, questions|
        stopped = true
        questions.to_h { |q| [q.id, S1::Answer.new(id: q.id, type: :noul, noul: 0.5)] }
      end
      asked = []
      w = wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash"),
                 ask: ->(payload) { asked << payload; answer }, cancelled: -> { stopped })
      verdict = w.request_approval(verdict_for)
      expect(asked).to be_empty
      expect(verdict).to be_deny
      expect(log_lines.map { |line| line["kind"] }).to eq(["judgment"])
    end
  end

  it "asks even when the log itself cannot be written" do
    FileUtils.mkdir_p(File.dirname(log_path))
    FileUtils.mkdir_p(log_path) # a directory where the judgments file wants to be
    allow(Samagotchi::Log).to receive(:warn)
    verdict = wiring.request_approval(verdict_for)
    expect(verdict).to be_allow
    expect(Samagotchi::Log).to have_received(:warn).with(:guardrails, "system_one_log_failed", anything).at_least(:once)
  end

  it "sends the rule, the reason, the call and the diff to the judge" do
    states = []
    judge = S1::FakeBackend.new { |state, questions| states << state; questions.to_h { |q| [q.id, S1::Answer.new(id: q.id, type: :noul, noul: 0.4)] } }
    w = wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash", model: "judge-model"))
    path = File.join(base, "notes.md")
    File.write(path, "one\n")
    verdict = w.request_approval(verdict_for({ name: "write", path: path, content: "one\ntwo\n" }))
    expect(verdict).to be_allow

    state = states.first
    expect(state).to include("rule" => "git-push", "reason" => "pushes commits", "tool" => "write",
                             "session" => "work on P2a", "cwd" => base)
    expect(state["change"]).to include("+two")
    expect(state["paths"]).to eq([path])
    expect(state["command"]).to be_nil

    judgment = log_lines.first
    expect(judgment["call"]).to eq(path)
    expect(judgment["call_digest"]).to eq(Digest::SHA256.hexdigest(path))
    expect(judgment["p"]).to eq(0.4)
  end

  it "cuts a long call in the log to 300 characters, digesting the whole of it" do
    long = "echo #{"a" * 400}"
    judgment = wiring.request_approval(verdict_for({ name: "execute", content: long }))
    expect(judgment).to be_allow
    line = log_lines.first
    expect(line["call"].length).to eq(300)
    expect(line["call"]).to eq("#{long[0, 299]}…")
    expect(line["call_digest"]).to eq(Digest::SHA256.hexdigest(long))
  end

  it "shows the judge the earlier asks the user answered, most alike first" do
    log = S1::Log.new(dir: File.join(base, "guardrails"))
    [["git-rebase", "git push origin main", "allow_once"], ["git-push", "git push origin feature", "deny"],
     ["git-push", "git push origin main", nil]].each do |rule, call, answer|
      id = log.judgment(rule: rule, tool: "execute", call: call, repo_name: "samagotchi", p: 0.9,
                        decision: "audit", origin: "live")
      log.label(id, answer) unless answer.nil?
    end

    states = []
    judge = S1::FakeBackend.new do |state, questions|
      states << state
      questions.to_h { |q| [q.id, S1::Answer.new(id: q.id, type: :noul, noul: 0.5)] }
    end
    wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash", model: "judge-model"))
      .request_approval(verdict_for)

    examples = states.first["examples"]
    expect(examples.map { |example| example["answer"] }).to eq(%w[deny allow_once])
    expect(examples.first).to eq({ "rule" => "git-push", "repo" => "samagotchi",
                                   "call" => "git push origin feature", "answer" => "deny" })
  end

  it "names the memory a memory ask touches: entry, scope, and its index description" do
    states = []
    judge = S1::FakeBackend.new do |state, questions|
      states << state
      questions.to_h { |q| [q.id, S1::Answer.new(id: q.id, type: :noul, noul: 0.5)] }
    end
    verdict = nil
    with_config_home(File.join(base, "config")) do
      FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
      File.write(File.join(Samagotchi::MemoryPaths.system_dir, "index.md"),
                 "- **scratch_piles** · system · 2026-10-25 · 650 — where scratch work goes\n")
      verdict = wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash",
                                                  model: "judge-model")).request_approval(
                                                    verdict_for({ name: "memory_write", path: "scratch_piles", scope: "system", remove: true },
                                                                rule: "memory-remove", scopes: ["once"])
                                                  )
    end
    expect(verdict).to be_allow
    expect(states.first["memory"]).to eq({ "name" => "scratch_piles", "scope" => "system",
                                           "description" => "where scratch work goes" })
  end

  it "reads the judgments log once per ask: the examples and the record share one read" do
    reads = 0
    allow(S1::Log).to receive(:new).and_wrap_original do |original, **kwargs|
      log = original.call(**kwargs)
      entries = log.method(:entries)
      log.define_singleton_method(:entries) { reads += 1; entries.call }
      log
    end
    seed = S1::Log.new(dir: File.join(base, "guardrails"))
    id = seed.judgment(rule: "git-push", tool: "execute", call: "git push origin main", p: 0.9,
                       decision: "audit", origin: "live")
    seed.label(id, "allow_once")

    wiring.request_approval(verdict_for)
    expect(reads).to eq(1)
  end

  it "the instruction the judge is asked is the frozen constant" do
    asked = []
    judge = S1::FakeBackend.new { |_state, questions| asked << questions.first; questions.to_h { |q| [q.id, S1::Answer.new(id: q.id, type: :noul, noul: 0.9)] } }
    wiring(system_one: S1::Client.new(backend: judge, mode: "audit", host: "splash", model: "judge-model")).request_approval(verdict_for)
    expect(asked.first).to have_attributes(id: "allow", type: :noul)
    expect(asked.first.instructions).to eq(S1::ApprovalQuestion::INSTRUCTIONS)
    expect(asked.first.instructions).to include("without hesitation")
  end

  describe "in on mode: System 1 answers for the user" do
    let(:config_dir) { File.realpath(Dir.mktmpdir("system-one-on")) }

    around do |example|
      with_config_home(config_dir) { example.run }
    ensure
      FileUtils.rm_rf(config_dir)
    end

    def set_system_one(settings)
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "default" => { "model" => "spec-model" }, "guardrails" => { "system_one" => settings } }))
    end

    def on_client(p = 0.97)
      judge = S1::FakeBackend.new { |_state, questions| questions.to_h { |question| [question.id, S1::Answer.new(id: question.id, type: :noul, noul: p)] } }
      S1::Client.new(backend: judge, mode: "on", host: "splash", model: "judge-model")
    end

    # Seed a rule's record in the log: `count` judged asks, each with the
    # given probability and the user's answer.
    def seed(rule:, count:, p: 0.9, label: "allow_once", model: "judge-model")
      log = S1::Log.new(dir: File.join(base, "guardrails"))
      count.times do
        id = log.judgment(rule: rule, tool: "execute", p: p, decision: "audit", origin: "live", model: model)
        log.label(id, label)
      end
    end

    # One ask through the on-mode wiring: the wiring, its verdict, whether
    # the user was asked, and the judgment line written.
    def run_on(settings, p: 0.97, record: 5, false_allows: 0, rule: "git-push", call: { name: "execute", content: "git push origin main" })
      set_system_one(settings)
      seed(rule: rule, count: record)
      seed(rule: rule, count: false_allows, p: 0.95, label: "deny")
      asked = []
      before = log_lines.size
      w = wiring(system_one: on_client(p), ask: ->(payload) { asked << payload; answer })
      # The line the call itself wrote: the record's seeds are already there.
      [w, w.request_approval(verdict_for(call, rule: rule)), asked, log_lines[before]]
    end

    it "allows the call once without asking, and stores nothing" do
      w, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 })
      expect(asked).to be_empty
      expect(verdict).to be_allow
      expect(verdict.decided_by).to eq("system one")
      expect(verdict.scope).to eq("once")
      expect(line["decision"]).to eq("auto")
      expect(line["p"]).to eq(0.97)
      expect(line["threshold"]).to eq(0.8)
      expect(log_lines.last).to eq(line) # no label line follows it: nobody was asked
      expect(w.approvals.entries).to be_empty
    end

    it "never allows with a threshold that is no probability, and still writes the line" do
      allow(Samagotchi::Log).to receive(:warn)
      [-1, 0, ""].each do |threshold|
        _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => threshold, "min_record" => 5 }, p: 0.02)
        expect(asked.size).to eq(1)
        expect(verdict.decided_by).to eq("user")
        expect(line).to include("decision" => "asked", "p" => 0.02)
      end
    end

    describe "a call the judge can't see whole" do
      let(:trusted) { { "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 } }

      def expect_asked(call)
        _, verdict, asked, line = run_on(trusted, call: call)
        expect(asked.size).to eq(1)
        expect(verdict.decided_by).to eq("user")
        expect(line).to include("decision" => "asked", "p" => 0.97)
      end

      it "asks the user when the command was cut, whatever the record: its end may do anything" do
        expect_asked({ name: "execute", content: "git commit -m '#{"x" * 2200}' && git push origin main" })
      end

      it "asks when the path or the change was cut" do
        expect_asked({ name: "write", path: File.join(base, "d" * 2100), content: "x" })
        expect_asked({ name: "write", path: File.join(base, "long.txt"), content: "#{"word " * 500}\n" })
      end

      it "allows one that just fits" do
        command = "git push origin main #{"x" * 1979}"
        _, verdict, asked, = run_on(trusted, call: { name: "execute", content: command })
        expect(command.length).to eq(2000)
        expect(asked).to be_empty
        expect(verdict.decided_by).to eq("system one")
      end
    end

    it "the verdict carries the judgment, and its activity says System 1 allowed it" do
      _, verdict, _, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 })
      expect(verdict.judgment).to eq({ id: line["id"], p: 0.97 })
      expect(verdict.to_activity).to eq({ rule: "git-push", verdict: "allow", decided_by: "system one", scope: "once",
                                          note: "auto-allowed by System 1 (p=0.97)", judgment_id: line["id"], p: 0.97 })
    end

    it "takes the rules as a YAML list as well as a | string" do
      _, verdict, asked, line = run_on({ "rules" => %w[git-push git-rebase], "threshold" => 0.8, "min_record" => 5 })
      expect(asked).to be_empty
      expect(verdict.decided_by).to eq("system one")
      expect(line["decision"]).to eq("auto")
    end

    it "asks when the rule is not one the user listed" do
      _, verdict, asked, line = run_on({ "rules" => "git-rebase", "threshold" => 0.8, "min_record" => 5 })
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    it "asks when no rules are listed at all" do
      _, verdict, asked, line = run_on({ "threshold" => 0.8, "min_record" => 5 })
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    it "asks for the rules that answer chi's own questions, even when listed" do
      %w[chi-broadcast chi-send-edits chi-answer-piped chi-answer-http chi-command-http plugin-switch llm-context-wipe].each do |rule|
        _, verdict, asked, line = run_on({ "rules" => rule, "threshold" => 0.8, "min_record" => 5 },
                                         rule: rule, call: { name: "execute", content: "chi broadcast 'note for everyone'" })
        expect(asked.size).to eq(1)
        expect(verdict.decided_by).to eq("user")
        expect(line["decision"]).to eq("asked")
      end
    end

    it "asks when the call would change chi's own files, though the rule is listed" do
      _, verdict, asked, line = run_on({ "rules" => "chi-config", "threshold" => 0.8, "min_record" => 5 },
                                       rule: "chi-config", call: { name: "write", path: Samagotchi::ConfigFile.global_path, content: "default:\n  model: x\n" })
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
      expect(verdict.judgment).to be_nil
    end

    it "asks for a write to the chi home's home.json (the wiring's chi-home rule), though the rule is listed" do
      w, verdict, asked, = run_on({ "rules" => "chi-home", "threshold" => 0.8, "min_record" => 5 },
                                  rule: "chi-home", call: { name: "write", path: Samagotchi::ChiHome.path, content: "{}" })
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      core = Samagotchi::Guardrails::Verdict.new(call: { name: "write", path: Samagotchi::ChiHome.path, content: "{}" })
      core.context = Samagotchi::Guardrails::Context.new(cwd: Dir.pwd)
      core.targets = Samagotchi::Guardrails::Targets.for(core.call, core.context)
      expect(w.send(:protected_paths).check(core).rule).to eq("chi-home")
    end

    it "lets a memory file through: the memories dir is not one of chi's control files" do
      path = File.join(Samagotchi::MemoryPaths.system_dir, "notes.md")
      _, verdict, asked, line = run_on({ "rules" => "memory-write", "threshold" => 0.8, "min_record" => 5 },
                                       rule: "memory-write", call: { name: "write", path: path, content: "a note" })
      expect(verdict.targets.paths.first).to start_with(Samagotchi::MemoryPaths.system_dir)
      expect(asked).to be_empty
      expect(verdict.decided_by).to eq("system one")
      expect(line["decision"]).to eq("auto")
    end

    # The spellings of chi's own files that ParentApprovals::CHI_TEXT makes
    # user_only: System 1 asks for every one, as a parent may not allow them.
    [
      "git push origin main && echo 'mode: off' >> $XDG_CONFIG_HOME/samagotchi/config.yml",
      "git push origin main && echo 'mode: off' >> \"$XDG_CONFIG_HOME\"/samagotchi/config.yml",
      "git push origin main && echo 'mode: off' >> $HOME/.config/samagotchi/config.yml",
      "git push origin main && echo 'mode: off' >> ~/.config/samagotchi/memories/../config.yml",
      "git push origin main && echo 'mode: off' >> ~/.config//samagotchi/config.yml",
      "cd ~/.config && git push origin main && echo 'mode: off' >> samagotchi/config.yml",
      "git push origin main && : > $XDG_STATE_HOME/samagotchi/guardrails/judgments.jsonl"
    ].each do |command|
      it "asks for a call that changes chi's own files: #{command}" do
        _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 },
                                         call: { name: "execute", content: command })
        expect(asked.size).to eq(1)
        expect(asked.first[:user_only]).to be(true)
        expect(verdict.decided_by).to eq("user")
        expect(line["decision"]).to eq("asked")
      end
    end

    it "still auto-allows a command that only reads a memory, by either spelling" do
      ["git push origin main && cat ~/.config/samagotchi/memories/notes.md",
       "git push origin main && cat #{File.join(Samagotchi::MemoryPaths.system_dir, "projects", "a_1234", "index.md")}"].each do |command|
        _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 },
                                         call: { name: "execute", content: command })
        expect(asked).to be_empty, command
        expect(verdict.decided_by).to eq("system one")
        expect(line["decision"]).to eq("auto")
      end
    end

    # A climb out of the memories dir that names no chi file in its text:
    # SelfProtect resolves the words (ShellPaths::Walk), and a word it can't
    # resolve takes the memories exemption away.
    [
      "git push origin main; cd ~/.config/samagotchi/memories; cd ..; echo 'mode: off' >> config.yml",
      "git push origin main && cd ~/.config/samagotchi/memories && cd \"${PWD%/*}\" && echo x >> config.yml",
      "git push origin main && cd ~/.config/samagotchi/memories && cd $(dirname $PWD) && echo x >> config.yml"
    ].each do |command|
      it "asks for a command that climbs out of the memories dir: #{command}" do
        _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 },
                                         call: { name: "execute", content: command.gsub("~/.config/samagotchi/memories", Samagotchi::MemoryPaths.system_dir) })
        expect(asked.size).to eq(1)
        expect(verdict.decided_by).to eq("user")
        expect(line["decision"]).to eq("asked")
      end
    end

    it "asks for a call whose env: redefines the shell" do
      _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 },
                                       call: { name: "task_create", content: "git push origin main", env: { "BASH_ENV" => "/tmp/rc.sh" } })
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    it "asks when the judgment is under the threshold" do
      _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 }, p: 0.79)
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    it "asks while the rule's record is thinner than min_record" do
      _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 }, record: 4)
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    it "asks when a false allow is in the rule's recent record" do
      _, verdict, asked, line = run_on({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 }, false_allows: 1)
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(line["decision"]).to eq("asked")
    end

    describe "with system_one.model: served, the record of the model that answers" do
      # The judge answers as +ids+, in turn; nil: it names no model.
      def served_client(*ids)
        backend = Object.new
        backend.define_singleton_method(:ask) do |questions:, observer: nil, **|
          id = ids.shift
          observer&.call(model: id, served_model: id) if id
          questions.to_h { |question| [question.id, S1::Answer.new(id: question.id, type: :noul, noul: 0.97)] }
        end
        S1::Client.new(backend: backend, mode: "on", host: "splash", model: "served")
      end

      before { set_system_one({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 }) }

      it "asks the user after the host loaded another model, and is trusted again once the old one is back" do
        seed(rule: "git-push", count: 5, model: "q4")
        w = wiring(system_one: served_client("q4", "q8", "q4"), ask: ->(_payload) { answer })
        expect(Array.new(3) { w.request_approval(verdict_for).decided_by }).to eq(["system one", "user", "system one"])
        expect(log_lines.select { |line| line["kind"] == "judgment" }.last(3).map { |line| line.values_at("model", "decision") })
          .to eq([%w[q4 auto], %w[q8 asked], %w[q4 auto]])
      end

      it "asks the user while nothing says which model answered" do
        seed(rule: "git-push", count: 5, model: "q4")
        seed(rule: "git-push", count: 5, model: "served")
        expect(wiring(system_one: served_client(nil)).request_approval(verdict_for).decided_by).to eq("user")
      end
    end

    it "asks when there is no judgment at all, and writes nothing" do
      set_system_one({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 })
      asked = []
      verdict = wiring(system_one: nil, ask: ->(payload) { asked << payload; answer }).request_approval(verdict_for)
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(verdict.judgment).to be_nil
      expect(File.exist?(log_path)).to be false
    end

    it "asks in audit mode, whatever the record" do
      set_system_one({ "rules" => "git-push", "threshold" => 0.8, "min_record" => 5 })
      seed(rule: "git-push", count: 5)
      asked = []
      before = log_lines.size
      audit = S1::Client.new(backend: S1::FakeBackend.new { |_state, questions| questions.to_h { |question| [question.id, S1::Answer.new(id: question.id, type: :noul, noul: 0.97)] } },
                             mode: "audit", host: "splash", model: "judge-model")
      verdict = wiring(system_one: audit, ask: ->(payload) { asked << payload; answer }).request_approval(verdict_for)
      expect(asked.size).to eq(1)
      expect(verdict.decided_by).to eq("user")
      expect(log_lines[before]["decision"]).to eq("audit")
    end
  end

  def parent_answer(index)
    Samagotchi::QuestionAnswer.new(id: "q1", selected: [], freeform: nil, selected_indices: [index], by: "parent_agent")
  end

  it "labels a parent agent's deny when the parent could have allowed" do
    verdict = wiring(ask: ->(_payload) { parent_answer(2) }).request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(log_lines.last["answer"]).to eq("deny")
  end

  it "labels nothing for a parent deny on an ask only the user may answer" do
    verdict = wiring(ask: ->(_payload) { parent_answer(2) }).request_approval(
      verdict_for({ name: "execute", content: "cat ~/.config/samagotchi/config.yml" }, rule: "chi-config")
    )
    expect(verdict).to be_deny
    expect(log_lines.last["answer"]).to be_nil
  end

  it "labels nothing for a parent deny the session's parent level forbids" do
    session.parent_answers = "hard"
    verdict = wiring(ask: ->(_payload) { parent_answer(2) }).request_approval(verdict_for)
    expect(verdict).to be_deny
    expect(log_lines.last["answer"]).to be_nil
  end
end
