# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/plugin/context"
require_relative "support/fake_provider_server"

# The guard over every writer (AnsweredModel): on a session and a judge set
# to `served`, no record names a model by the word. A field that keeps the
# configured text ends in _configured.
RSpec.describe "Model names in chi's records, on main:served" do
  around do |example|
    FakeProviderServer.without_webmock do
      Dir.mktmpdir("model-names") { |state| with_env("XDG_STATE_HOME" => state) { example.run } }
    end
  end

  let(:server) { FakeProviderServer.start }
  let(:registry) { Samagotchi::HostRegistry.new(hosts_config: { "main" => { url: server.base_url, api: :openai } }) }
  let(:state_root) { File.join(ENV.fetch("XDG_STATE_HOME"), "samagotchi") }
  let(:sessions) { File.join(state_root, "sessions") }
  let(:log_path) { File.join(ENV.fetch("XDG_STATE_HOME"), "chi.log") }
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "main:served") }

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::Config).to receive(:get).and_call_original
    { "guardrails.system_one.mode" => "audit", "system_one.host" => "main", "system_one.model" => "served" }.each do |key, value|
      allow(Samagotchi::Config).to receive(:get).with(key).and_return(value)
    end
    Samagotchi::SystemOne::HttpBackend.reset_served_seen!
    Samagotchi::Log.configure(path: log_path, level: :debug, stderr: false)
  end

  after { server.stop }

  def serve(id)
    server.default("/v1/models", json: { "object" => "list", "data" => [{ "id" => id }] })
    server.default("/v1/systemone", json: { "model" => id, "answers" => { "allow" => { "type" => "noul", "noul" => 0.97 } } })
  end

  def approve(engine)
    wiring = engine.instance_variable_get(:@guardrail_wiring)
    wiring.interface = :worker
    wiring.instance_variable_set(:@ask, ->(q) { Samagotchi::QuestionAnswer.new(id: q[:id], selected: ["Allow once"], selected_indices: [0]) })
    verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute", content: "git push" })
    verdict.ask!("pushes commits", rule: "git-push", source: "config", scopes: %w[once])
    verdict.context = Samagotchi::Guardrails::Context.new(cwd: Dir.pwd, session_id: engine.session.id)
    verdict.targets = Samagotchi::Guardrails::Targets.for(verdict.call, verdict.context)
    wiring.request_approval(verdict)
  end

  # Every "...model...": value pair of a JSON value, however deep.
  def model_fields(value)
    case value
    when Hash then value.flat_map { |key, item| (key.to_s.include?("model") ? [[key.to_s, item]] : []) + model_fields(item) }
    when Array then value.flat_map { |item| model_fields(item) }
    else []
    end
  end

  def moving(pairs)
    pairs.reject { |key, _| key.end_with?("_configured") }.select { |_, value| Samagotchi::AnsweredModel.moving?(value) }
  end

  it "names the model in every record, and only the session file keeps the word" do
    serve("q4")
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "main:served", working_directory: Dir.pwd)
    session.save(state_dir: sessions)
    engine.session = session
    server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))
    engine.run_turn(session, "hi")
    approve(engine)
    server.enqueue("/v1/chat/completions", json: { choices: [{ message: { content: "ok." }, finish_reason: "stop" }] })
    Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: engine.send(:plugin_host)).ask_model(messages: [], prompt: "q?")

    judgments = File.readlines(File.join(state_root, "guardrails", "judgments.jsonl")).map { |line| JSON.parse(line) }
    runs = Dir.glob(File.join(state_root, "system_one", "**", "*.jsonl")).flat_map { |path| File.readlines(path).map { |line| JSON.parse(line) } }
    analytics = JSON.parse(File.read(Samagotchi::AnalyticsFile.path(Samagotchi::Session.session_dir(session.id, state_dir: sessions))))
    log = File.read(log_path).scan(/(\S*model\S*?)=("[^"]*"|\S+)/).map { |key, value| [key, value.delete('"')] }

    expect(judgments.first).to include("model" => "q4", "model_configured" => "served")
    expect(runs.find { |run| run["kind"] == "run" }).to include("model" => "q4", "session_model" => "main:q4")
    expect(log).to include(%w[model q4])
    { judgments: judgments, runs: runs, analytics: analytics }.each do |name, records|
      expect(model_fields(records)).not_to be_empty, name.to_s
      expect(moving(model_fields(records))).to eq([]), name.to_s
    end
    expect(moving(log)).to eq([])

    expect(JSON.parse(File.read(Samagotchi::Session.session_file(session.id, state_dir: sessions)))["model_name"]).to eq("main:served")
  end
end
