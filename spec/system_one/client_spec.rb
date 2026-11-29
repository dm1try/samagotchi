# frozen_string_literal: true

require "tmpdir"
require "samagotchi/cancellation_controller"
require "samagotchi/host_registry"
require "samagotchi/system_one"

RSpec.describe Samagotchi::SystemOne::Client do
  def question(id) = Samagotchi::SystemOne::Question.new(id: id, type: :noul, instructions: "allow #{id}?")
  def answer(id, p) = Samagotchi::SystemOne::Answer.new(id: id, type: :noul, noul: p)
  def client(backend, mode: "audit") = described_class.new(backend: backend, mode: mode, host: "one")

  # One warn and a nil: the ask goes to the user exactly as it would have.
  def expect_no_judgment(reason)
    expect(Samagotchi::Log).to receive(:warn).with(
      :guardrails, "system_one_failed",
      hash_including(echo: /system one: .*#{reason}/, host: "one")
    ).once
  end

  it "answers every question it is asked, in the order asked" do
    backend = Samagotchi::SystemOne::FakeBackend.new { |_state, questions| questions.to_h { |q| [q.id, answer(q.id, 0.98)] } }
    answers = client(backend).ask(state: "git push origin main",
                                  questions: { "git-push" => question("git-push"),
                                               "commit" => { "type" => "noul", "instructions" => "allow a commit?" } })
    expect(answers.keys).to eq(%w[git-push commit])
    expect(answers["commit"]).to have_attributes(type: :noul, noul: 0.98)
  end

  it "takes the turn's cancel controller and still answers" do
    backend = Samagotchi::SystemOne::FakeBackend.new { |_state, questions| questions.to_h { |q| [q.id, answer(q.id, 0.5)] } }
    answers = client(backend).ask(state: "x", questions: { "a" => question("a") },
                                  cancel_controller: Samagotchi::CancellationController.new)
    expect(answers["a"].noul).to eq(0.5)
  end

  it "lets a turn's cancel through: it is not a failed judgment" do
    backend = Object.new
    def backend.ask(state:, questions:, cancel_controller: nil) = raise(Samagotchi::LLM::RequestCancelled, "user")

    expect(Samagotchi::Log).not_to receive(:warn)
    expect { client(backend).ask(state: "x", questions: { "a" => question("a") }) }
      .to raise_error(Samagotchi::LLM::RequestCancelled)
  end

  it "is nil with no questions, and asks for nothing" do
    expect(client(Samagotchi::SystemOne::FakeBackend.new).ask(state: "x", questions: {})).to be_nil
  end

  it "is nil and warns when the backend fails" do
    expect_no_judgment("BackendError: the judge is asleep")
    backend = Samagotchi::SystemOne::FakeBackend.new(failing: true, error: "the judge is asleep")
    expect(client(backend).ask(state: "x", questions: { "a" => question("a") })).to be_nil
  end

  it "is nil and warns when the backend returns something that isn't answers" do
    backend = Object.new
    def backend.ask(state:, questions:, cancel_controller: nil) = nil

    expect_no_judgment("the backend returned nil")
    expect(client(backend).ask(state: "x", questions: { "a" => question("a") })).to be_nil
  end

  it "is nil and warns when a question gets no answer, or a malformed one" do
    expect_no_judgment("no answer for b")
    backend = Samagotchi::SystemOne::FakeBackend.new({ "a" => answer("a", 0.99) })
    expect(client(backend).ask(state: "x", questions: { "a" => question("a"), "b" => question("b") })).to be_nil

    expect_no_judgment("no answer for a")
    nil_answer = Samagotchi::SystemOne::FakeBackend.new({ "a" => nil })
    expect(client(nil_answer).ask(state: "x", questions: { "a" => question("a") })).to be_nil
  end

  it "refuses questions that aren't a hash of id => question" do
    expect { client(Samagotchi::SystemOne::FakeBackend.new).ask(state: "x", questions: "allow?") }
      .to raise_error(ArgumentError, /questions must be a hash/)
  end

  it "takes a run id it has no use for: a caller asks a bare client and a Recording alike" do
    answer = Samagotchi::SystemOne::Answer.new(id: "a", type: :noul, noul: 0.9)
    backend = Samagotchi::SystemOne::FakeBackend.new({ "a" => answer })
    expect(client(backend).ask(state: "x", questions: { "a" => question("a") }, run_id: "j/1")).to eq("a" => answer)
  end

  describe "the observer" do
    it "is told why there is no judgment" do
      told = {}
      allow(Samagotchi::Log).to receive(:warn)
      backend = Samagotchi::SystemOne::FakeBackend.new(failing: true, error: "asleep")
      expect(client(backend).ask(state: "x", questions: { "a" => question("a") }, observer: ->(**facts) { told.merge!(facts) })).to be_nil
      expect(told).to include(failure: "Samagotchi::SystemOne::BackendError", failure_text: /asleep/)
    end

    it "changes nothing the backend is asked without one" do
      backend = double("backend")
      expect(backend).to receive(:ask).with(state: "x", questions: [question("a")], cancel_controller: nil).and_return({})
      allow(Samagotchi::Log).to receive(:warn)
      client(backend).ask(state: "x", questions: { "a" => question("a") })
    end
  end

  describe "from_config" do
    let(:config_dir) { Dir.mktmpdir("system-one-config") }

    def registry = Samagotchi::HostRegistry.new(hosts_config: { "splash" => { host: "127.0.0.1", port: 8000, api: :openai } })

    around do |example|
      with_config_home(config_dir) { example.run }
    ensure
      FileUtils.rm_rf(config_dir)
    end

    def write_config(settings)
      shared, own = settings.partition { |key, _value| %w[host model timeout_ms].include?(key) }.map(&:to_h)
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "system_one" => shared, "guardrails" => { "system_one" => own } }))
    end

    it "is nil while the mode is off, the default" do
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).to be_nil
    end

    it "is nil when no host is named, whatever the mode" do
      write_config({ "mode" => "audit" })
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).to be_nil
    end

    it "builds a client for audit and on, with the host and model it reads" do
      write_config({ "mode" => "on", "host" => "splash", "model" => "Qwen3.8-Flash", "timeout_ms" => 1500 })
      client = described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))
      expect(client).to have_attributes(mode: "on", host: "splash", model: "Qwen3.8-Flash")
      expect(client.backend).to be_a(Samagotchi::SystemOne::HttpBackend)
    end

    it "overrides only the mode and failure log tag when requested" do
      write_config({ "mode" => "off", "host" => "splash", "model" => "configured-model", "timeout_ms" => 1500 })
      host_registry = registry
      built = nil
      allow(Samagotchi::SystemOne::HttpBackend).to receive(:new).and_wrap_original do |original, **kwargs|
        built = kwargs
        original.call(**kwargs)
      end
      client = described_class.from_config(host_registry: host_registry, mode: :audit, tag: :toolkit)
      expect(built.except(:env)).to eq(host_registry: host_registry, host: "splash", model: "configured-model", timeout_ms: 1500)
      expect(built[:env]).to be_the_process_env
      expect(client).to have_attributes(mode: "audit", host: "splash", model: "configured-model")

      allow(client.backend).to receive(:ask).and_raise(Samagotchi::SystemOne::BackendError, "failed")
      expect(Samagotchi::Log).to receive(:warn).with(
        :toolkit, "system_one_failed", hash_including(echo: /\[samagotchi:toolkit\] system one:/, host: "splash")
      )
      expect(client.ask(state: "x", questions: { "a" => question("a") })).to be_nil
    end

    it "takes the model a run names over the configured one" do
      write_config({ "mode" => "audit", "host" => "splash", "model" => "configured-model" })
      client = described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"), model: "run-model")
      expect(client.model).to eq("run-model")
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode")).model).to eq("configured-model")
    end

    it "reads the settings again on every call, so config.yml changes take effect" do
      write_config({ "mode" => "audit", "host" => "splash" })
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).not_to be_nil
      write_config({ "mode" => "off", "host" => "splash" })
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).to be_nil
    end

    # D1: the keys moved, with no alias. The user's config still says the old
    # ones until they edit it, and that has to fail safe.
    it "is nil, so nothing auto-allows, while host and model sit under the old guardrails.system_one keys" do
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "guardrails" => { "system_one" => { "mode" => "on", "host" => "splash", "model" => "m", "timeout_ms" => 9000 } } }))
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).to be_nil
      expect(described_class.configured_timeout_ms).to eq(described_class::DEFAULT_TIMEOUT_MS)
    end

    it "names what stops a judgment, from the settings alone" do
      reason = ->(mode) { described_class.no_judgment_reason(host_registry: registry, mode: mode) }
      write_config({ "mode" => "on", "model" => "m" })
      expect(reason.call("on")).to eq("system_one.host is not set")
      expect(reason.call("off")).to be_nil

      write_config({ "mode" => "on", "host" => "splash", "model" => "m" })
      expect(reason.call("audit")).to be_nil

      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "system_one" => { "host" => "splash" }, "guardrails" => { "system_one" => { "mode" => "on", "model" => "m" } } }))
      expect(reason.call("on")).to eq("guardrails.system_one still sets a key that moved to system_one")
    end

    it "names a served host's refusal from what was listed, with no request, and nil while nothing is known" do
      write_config({ "mode" => "on", "host" => "splash", "model" => "served" })
      known = registry
      expect(described_class.no_judgment_reason(host_registry: known, mode: "on")).to be_nil

      allow(known).to receive(:cached_served_refusal).with("served", host: "splash")
                                                     .and_return("host splash lists 2 models (a, b); served needs exactly one: pick one with /model")
      expect(described_class.no_judgment_reason(host_registry: known, mode: "on")).to include("host splash lists 2 models")
    end

    it "is nil on a file half moved, so another model can't answer under approvals' clean record" do
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "system_one" => { "host" => "splash" }, "guardrails" => { "system_one" => { "mode" => "on", "model" => "m" } } }))
      expect(described_class.from_config(host_registry: registry, mode: "on")).to be_nil
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "system_one" => { "host" => "splash" }, "guardrails" => { "system-one" => { "mode" => "on", "model" => "m" } } }))
      expect(described_class.from_config(host_registry: registry, mode: "on")).to be_nil
      File.write(File.join(config_dir, "samagotchi", "config.yml"),
                 YAML.dump({ "system_one" => { "host" => "splash", "model" => "m" }, "guardrails" => { "system_one" => { "mode" => "on" } } }))
      expect(described_class.from_config(host_registry: registry, mode: "on")).to have_attributes(host: "splash", model: "m")
    end

    it "is nil for a mode the settings don't have, with config's own warning" do
      write_config({ "mode" => "sometimes", "host" => "splash" })
      expect(Samagotchi::Log).to receive(:warn).with(:config, "invalid_value",
                                                     hash_including(echo: /guardrails\.system_one\.mode/))
      expect(described_class.from_config(host_registry: registry, mode: Samagotchi::Config.get("guardrails.system_one.mode"))).to be_nil
    end
  end
end
