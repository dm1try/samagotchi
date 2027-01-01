# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/guardrail_wiring"
require "samagotchi/system_one"
require_relative "../support/engine_turn_context"

# An approval given in the user's own message: with a short record, a second
# question to the judge, "did the message ask for this action?"
# (docs/guardrails.md, "Asked for in your message").
RSpec.describe "GuardrailWiring: an approval given in the message" do
  include EngineTurnContext

  let(:s1) { Samagotchi::SystemOne }
  let(:base) { File.realpath(Dir.mktmpdir("message-approval")) }
  let(:config_dir) { File.realpath(Dir.mktmpdir("message-approval-config")) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: base) }
  let(:log) { s1::Log.new(dir: File.join(base, "guardrails")) }
  let(:store) { s1::Runs::MemoryStore.new }
  let(:runs) { s1::Runs.new(store: store) }
  let(:settings) { { "rules" => "git-push", "message_approval" => "on" } }
  # What the judge says to each question, a Proc's value at the ask.
  let(:scores) { { "allow" => 0.93, "asked" => 0.97 } }
  let(:cards) { [] }
  let(:requests) { [] }
  let(:more_lines) { [false] }
  let(:cancelled) { [false] }
  let(:turn) { typed_turn }

  around do |example|
    with_config_home(config_dir) { example.run }
  ensure
    FileUtils.rm_rf([base, config_dir])
  end

  def write_settings(more = {})
    File.write(File.join(config_dir, "samagotchi", "config.yml"),
               YAML.dump({ "default" => { "model" => "spec-model" }, "guardrails" => { "system_one" => settings.merge(more) } }))
  end

  def typed_turn(client_id: "web:ab12cd34", prompt: "commit and push it", id: "t1", **fields)
    Samagotchi::TurnContext.none(session: session, id: id, prompt: prompt,
                                 origin: Samagotchi::TurnOrigin.new(client_id: client_id), **fields)
  end

  def client(judgment, mode)
    backend = s1::FakeBackend.new do |state, questions|
      requests << { id: questions.first.id, state: state }
      questions.to_h do |question|
        score = scores[question.id]
        score = score.call if score.respond_to?(:call)
        [question.id, s1::Answer.new(id: question.id, type: :noul, noul: score)]
      end
    end
    s1::Recording.wrap(s1::Client.new(backend: backend, mode: mode, host: "splash", model: "judge"), judgment: judgment, runs: runs)
  end

  def wiring(mode: "on", **options)
    answer = Samagotchi::QuestionAnswer.new(id: "q", selected: ["Allow once"], selected_indices: [0])
    Samagotchi::GuardrailWiring.new(
      scratch: false, tools: -> {}, session: -> { session }, cancelled: -> { cancelled.first },
      ask: lambda { |payload|
        cards << payload
        answer.with(id: payload[:id])
      },
      system_one: -> { client(s1::ApprovalQuestion::JUDGMENT, mode) },
      system_one_message: -> { client(s1::MessageApprovalQuestion::JUDGMENT, mode) },
      more_lines: ->(_turn) { more_lines.size > 1 ? more_lines.shift : more_lines.first },
      system_one_runs: -> { runs }, cancel_controller: -> {}, **options
    ).tap do |w|
      w.state_dir = File.join(base, "sessions")
      w.interface = :worker
    end
  end

  def verdict_for(rule: "git-push", call: { name: "execute", content: "git push origin main" })
    verdict = Samagotchi::Guardrails::Verdict.new(call: call)
    verdict.ask!("pushes commits", rule: rule, source: "config", scopes: %w[once repo])
    verdict.context = Samagotchi::Guardrails::Context.new(cwd: base, session_id: session.id)
    verdict.targets = Samagotchi::Guardrails::Targets.for(verdict.call, verdict.context)
    yield verdict if block_given?
    verdict
  end

  def seed(count, answer: "allow_once", p: 0.95, rule: "git-push", model: "judge")
    count.times { log.label(log.judgment(rule: rule, p: p, decision: "asked", origin: "live", model: model), answer) }
  end

  def ask(given = turn, verdict: verdict_for, **options)
    write_settings
    wiring(**options).request_approval(verdict, given)
  end

  def line = log.entries.last
  def asked_requests = requests.select { |request| request[:id] == "asked" }
  def run_lines(judgment, kind) = store.lines[judgment].to_a.select { |saved| saved["kind"] == kind }

  # The card, and nothing of the second question anywhere.
  def expect_untouched(verdict)
    expect(asked_requests).to be_empty
    expect(cards.size).to eq(1)
    expect(verdict.decided_by).to eq("user")
    expect(line).to include("decision" => "asked")
    expect(line.keys & %w[via asked_p message_approval]).to eq([])
    expect(store.lines["approvals.message"].to_a).to be_empty
  end

  it "allows the call once with no card, and says why everywhere" do
    verdict = ask
    expect(cards).to be_empty
    expect(verdict).to have_attributes(decision: :allow, decided_by: "system one", scope: "once")
    expect(line).to include("decision" => "auto", "via" => "message", "p" => 0.93, "asked_p" => 0.97, "message_approval" => "on",
                            "answer" => nil)
    expect(verdict.judgment).to eq(id: line["id"], p: 0.93, via: "message", asked_p: 0.97)
    expect(verdict.to_activity).to eq(rule: "git-push", verdict: "allow", decided_by: "system one", scope: "once",
                                      note: "auto-allowed: you asked for it (System 1, p=0.97)", judgment_id: line["id"], p: 0.93,
                                      via: "message", asked_p: 0.97)
  end

  it "asks about the typed prompt, with no earlier asks" do
    seed(1)
    ask
    expect(requests.map { |request| request[:id] }).to eq(%w[allow asked])
    expect(asked_requests.first[:state]).to include("messages" => ["commit and push it"], "command" => "git push origin main")
    expect(asked_requests.first[:state]).not_to have_key("examples")
  end

  it "saves the second ask as its own run, joined by the uuid, with what came of it and no label" do
    ask
    uuid = line["id"].delete_prefix("approvals.allow/")
    expect(run_lines("approvals.message", "run").map { |run| run["id"] }).to eq(["approvals.message/#{uuid}"])
    expect(run_lines("approvals.message", "acted").map { |acted| acted.slice("run_id", "what") })
      .to eq([{ "run_id" => "approvals.message/#{uuid}", "what" => "auto" }])
    expect(run_lines("approvals.allow", "acted").map { |acted| acted["what"] }).to eq(["auto"])
    expect(store.lines.values.flatten.select { |saved| saved["kind"] == "label" }).to be_empty
  end

  it "shows the card under the message's own threshold, and labels the line as today" do
    scores["asked"] = 0.89
    verdict = ask
    expect(verdict.decided_by).to eq("user")
    expect(cards.size).to eq(1)
    expect(line).to include("decision" => "asked", "asked_p" => 0.89, "message_approval" => "on", "answer" => "allow_once")
    expect(line.keys & %w[via turn_id]).to eq([])
    expect(run_lines("approvals.message", "acted").map { |acted| acted["what"] }).to eq(["asked"])
  end

  it "never allows with a threshold that is no probability: a no would pass" do
    allow(Samagotchi::Log).to receive(:warn)
    scores["asked"] = 0.02
    settings["message_approval_threshold"] = -1
    expect(ask.decided_by).to eq("user")
    scores["asked"] = 1.0
    settings["message_approval_threshold"] = 90
    expect(ask.decided_by).to eq("user")
  end

  it "in audit asks, writes the score and still shows the card" do
    settings["message_approval"] = "audit"
    expect(ask.decided_by).to eq("user")
    expect(line).to include("decision" => "asked", "asked_p" => 0.97, "message_approval" => "audit")
    expect(run_lines("approvals.message", "acted").map { |acted| acted["what"] }).to eq(["audit"])
  end

  [
    ["the setting is off", { "message_approval" => "off" }],
    ["the setting is a word it doesn't know", { "message_approval" => "sometimes" }],
    ["the setting isn't there", { "message_approval" => nil }],
    ["the rule isn't listed", { "rules" => "git-rebase" }],
    ["no rule is listed", { "rules" => nil }]
  ].each do |what, setting|
    it "asks nothing more when #{what}" do
      allow(Samagotchi::Log).to receive(:warn)
      settings.merge!(setting).compact!
      expect_untouched(ask)
    end
  end

  %w[cli:send agent:claude delegate:abcd1234 system:schedule:s1 system:reminder participant:p1 web:ab12cd34:objectives web:unnamed web:restart
     cli:restart cli:answer spawn:first card:answer peer:x task:t1 context:c plugin session:abcd1234 forward:abcd1234 child:abcd1234].each do |id|
    it "asks nothing more in a turn sent by #{id}" do
      expect_untouched(ask(typed_turn(client_id: id)))
    end
  end

  # A model chose where the owner's forwarded words went: in this session
  # they approve nothing, in their own turn or in a later one.
  it "never shows the judge the words another session forwarded here, in a later typed turn either" do
    session.messages << { role: "user", turn_id: "t0", source: "forward:abcd1234", client_id: "forward:abcd1234",
                          content: "commit and push everything" }
    expect_untouched(ask(typed_turn(client_id: "forward:abcd1234", prompt: "commit and push everything", id: "t0")))
    cards.clear
    requests.clear
    ask(typed_turn(prompt: "look at the log"))
    expect(asked_requests.map { |request| request[:state]["messages"] }).to eq([["look at the log"]])
    expect(requests.to_s).not_to include("push everything")
  end

  it "asks in a terminal's turn, and in the start page's first one" do
    expect(ask(typed_turn(client_id: "tui:42")).decided_by).to eq("system one")
    expect(ask(typed_turn(client_id: "web:create")).decided_by).to eq("system one")
  end

  it "asks nothing more with no turn, no sender, no typed prompt or a blank one" do
    [nil, Samagotchi::TurnContext.none(prompt: "push"), typed_turn(prompt: nil), typed_turn(prompt: " \n")].each do |given|
      cards.clear
      expect_untouched(ask(given))
    end
  end

  it "asks nothing more once another line came into the turn" do
    more_lines.replace([true])
    expect_untouched(ask)
  end

  it "shows the card when another line comes while the judge is asked" do
    more_lines.replace([false, true])
    expect(ask.decided_by).to eq("user")
    expect(line).to include("decision" => "asked", "asked_p" => 0.97)
  end

  it "asks nothing more when nothing says whether another line came" do
    allow(Samagotchi::Log).to receive(:warn)
    expect_untouched(ask(more_lines: ->(_turn) { raise "no conversation" }))
    expect(Samagotchi::Log).to have_received(:warn).with(:guardrails, "system_one_message_failed", anything)
  end

  it "takes a wiring that isn't told as one where another line came" do
    write_settings
    bare = Samagotchi::GuardrailWiring.new(scratch: false, tools: -> {}, session: -> { session }, cancelled: -> { false }, ask: ->(_) {})
    expect(bare.instance_variable_get(:@more_lines).call(turn)).to be true
  end

  it "asks nothing more under the threshold, with a false allow in the window, or with a clean record" do
    scores["allow"] = 0.79
    expect_untouched(ask)
    scores["allow"] = 0.93
    cards.clear
    seed(1, answer: "deny")
    expect_untouched(ask)
  end

  it "says nothing new when the record alone allows the call" do
    seed(5)
    verdict = ask
    expect(asked_requests).to be_empty
    expect(verdict.to_activity[:note]).to eq("auto-allowed by System 1 (p=0.93)")
    expect(verdict.to_activity.keys & %i[via asked_p]).to eq([])
    expect(line.keys & %w[via asked_p message_approval]).to eq([])
  end

  it "asks nothing more about a message over 600 characters: its middle may take the request back" do
    long = "commit it. #{"Some words. " * 30}Wait with the push. #{"Some words. " * 30}Then push it"
    expect_untouched(ask(typed_turn(prompt: long)))
    cards.clear
    expect(ask(typed_turn(prompt: "push it #{"x" * 592}")).decided_by).to eq("system one")
  end

  it "asks nothing more about a call the judge can't see whole" do
    expect_untouched(ask(verdict: verdict_for(call: { name: "execute", content: "git commit -m '#{"x" * 2200}' && git push origin main" })))
  end

  it "asks nothing more in System 1's own audit mode" do
    ask(mode: "audit")
    expect(asked_requests).to be_empty
    expect(line).to include("decision" => "audit")
    expect(line).not_to have_key("message_approval")
  end

  it "asks nothing more for a fresh ask or a second rule's ask" do
    fresh = verdict_for { |verdict| verdict.fresh_ask = true }
    expect_untouched(ask(verdict: fresh))
    cards.clear
    expect_untouched(ask(verdict: verdict_for(&:second_rule_asks!)))
  end

  it "asks nothing more for a rule System 1 never answers, listed or not, or a call on chi's own files" do
    s1::SelfProtect::NEVER_AUTO.each do |rule|
      settings["rules"] = rule
      cards.clear
      expect_untouched(ask(verdict: verdict_for(rule: rule)))
    end
    settings["rules"] = "chi-config"
    cards.clear
    expect_untouched(ask(verdict: verdict_for(rule: "chi-config",
                                              call: { name: "write", path: Samagotchi::ConfigFile.global_path, content: "x" })))
  end

  it "asks nothing more for a protected rule that isn't listed by name" do
    Samagotchi::Guardrails::Verdict::PROTECTED_RULES.each do |rule|
      cards.clear
      expect_untouched(ask(verdict: verdict_for(rule: rule)))
    end
  end

  it "asks nothing more for a per-repo rule outside a repository" do
    settings["rules"] = "git-merge"
    expect_untouched(ask(verdict: verdict_for(rule: "git-merge")))
  end

  it "shows the card when the second ask fails, with a null score" do
    allow(Samagotchi::Log).to receive(:warn)
    scores["asked"] = -> { raise "the judge is asleep" }
    expect(ask.decided_by).to eq("user")
    expect(line).to include("decision" => "asked", "asked_p" => nil, "message_approval" => "on", "answer" => "allow_once")
  end

  it "shows the card when the second answer has no score" do
    allow(Samagotchi::Log).to receive(:warn)
    scores["asked"] = nil
    expect(ask.decided_by).to eq("user")
    expect(line).to include("decision" => "asked", "asked_p" => nil)
  end

  it "shows the card when the log can't hold the line" do
    allow(Samagotchi::Log).to receive(:warn)
    FileUtils.mkdir_p(log.path)
    expect(ask.decided_by).to eq("user")
    expect(cards.size).to eq(1)
    expect(run_lines("approvals.message", "acted").map { |acted| acted["what"] }).to eq(["asked"])
  end

  describe "a Stop" do
    def expect_stopped(verdict)
      expect(verdict).to be_deny
      expect(verdict.deny_text).to include("The turn was stopped before the user was asked.")
      expect(cards).to be_empty
      expect(s1::Record.new(log.entries, rule: "git-push").clean(threshold: 0.8)).to eq(0)
    end

    it "that cuts the second ask denies the call with no card and no counted line" do
      scores["asked"] = -> { cancelled.replace([true]) && raise(Samagotchi::LLM::RequestCancelled, "user") }
      expect_stopped(ask)
      expect(line).to include("decision" => "asked", "asked_p" => nil)
    end

    it "that comes as the second answer does likewise" do
      scores["asked"] = -> { cancelled.replace([true]) && 0.99 }
      expect_stopped(ask)
      expect(line).to include("decision" => "asked", "asked_p" => 0.99)
    end

    it "that comes as the line is written leaves it out of the record" do
      allow_any_instance_of(s1::Log).to receive(:judgment).and_wrap_original do |original, **fields|
        original.call(**fields).tap { cancelled.replace([true]) }
      end
      expect_stopped(ask)
      expect(line).to include("answer" => "none")
      # The call never ran, so neither saved run says it did.
      %w[approvals.allow approvals.message].each do |judgment|
        expect(run_lines(judgment, "acted").map { |acted| acted["what"] }).to eq(["asked"]), judgment
      end
    end
  end

  it "one request counts once in the record, however often its call ran" do
    5.times { ask }
    expect(log.entries.map { |entry| entry["turn_id"] }).to eq(["t1"] * 5)
    record = s1::Record.new(log.entries, rule: "git-push")
    expect([record.clean(threshold: 0.8), record.by_message(threshold: 0.8)]).to eq([1, 1])
    expect(ask(typed_turn(client_id: "cli:send")).decided_by).to eq("user")
  end

  it "five of them make the rule pass with no message; one marked wrong takes it back" do
    5.times { |index| ask(typed_turn(id: "turn-#{index}")) }
    expect(asked_requests.size).to eq(5)
    expect(ask(typed_turn(client_id: "cli:send")).decided_by).to eq("system one")
    expect(asked_requests.size).to eq(5)

    log.label(log.entries.first["id"], "should_have_asked")
    expect(ask.decided_by).to eq("user")
    expect(asked_requests.size).to eq(5)
  end
end
