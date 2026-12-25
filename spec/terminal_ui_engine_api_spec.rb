# frozen_string_literal: true

require "samagotchi/terminal_ui"
require "support/test_backend"

# The TUI reaches the Engine only through its public API; these pin the
# behaviour that used to rely on instance_variable_get/set.
RSpec.describe "TerminalUI ↔ Engine public API" do
  # /model and the first turn resolve the prompt profile; no /props probe here.
  before { allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil) }

  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "alpha" => { host: "alpha.test", port: 1111 },
      "beta" => { host: "beta.test", port: 2222 }
    })
  end
  let(:alpha_client) { registry.entries["alpha"].client }
  let(:beta_client) { registry.entries["beta"].client }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "alpha:gemma-small") { example.run } }

  def engine_of(ui) = ui.engine
  def tool_host_of(ui) = engine_tool_host(ui.engine)

  describe "guardrail interface" do
    it "is :non_interactive: no one is there to answer" do
      ui = Samagotchi::TerminalUI.new(host_registry: registry, prompt: "hi")
      expect(engine_of(ui).interface).to eq(:non_interactive)
    end
  end

  # One reader for the recap settings, as for a worker's Engine: the TUI
  # passes no recap: of its own, RecapSetup resolves the config.
  describe "recap settings", :recap do
    it "are read by RecapSetup alone, from a configured recap: section too" do
      with_env("SAMAGOTCHI_RECAP_MODEL" => "alpha:small") do
        expect(Samagotchi::RecapSetup).to receive(:build).with(nil, any_args).and_call_original

        ui = Samagotchi::TerminalUI.new(host_registry: registry)

        expect(ui.engine.recap.target).to have_attributes(model: "small")
      end
    end
  end

  describe "a default.model whose host isn't configured" do
    before { ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "nosuch:org/model" }

    it "starts on a valid --model without a word about the default" do
      ui = Samagotchi::TerminalUI.new(host_registry: registry, model_name: "beta:Qwen3-14B")

      expect(engine_of(ui).effective_model_name).to eq("beta:Qwen3-14B")
      expect(tool_host_of(ui).client).to be(beta_client)
    end

    it "refuses to start on it without --model" do
      expect { Samagotchi::TerminalUI.new(host_registry: registry) }
        .to raise_error(Samagotchi::ModelProfile::UnknownHost, %r{unknown host 'nosuch' in model 'nosuch:org/model'})
    end

    it "lets an Engine (a worker's) start on its session's model" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "beta:Qwen3-14B")

      expect(engine.effective_model_name).to eq("beta:Qwen3-14B")
    end
  end

  describe "runtime /model across hosts" do
    it "starts on the --model host without changing the default" do
      ui = Samagotchi::TerminalUI.new(host_registry: registry, model_name: "beta:Qwen3-14B")

      expect(tool_host_of(ui).client).to be(beta_client)
      expect(engine_of(ui).effective_model_name).to eq("beta:Qwen3-14B")
      expect(engine_of(ui).default_model_name).to eq("alpha:gemma-small")
    end
  end

  it "applies and announces a --model flag's effects after the session exists" do
    ui = Samagotchi::TerminalUI.new(host_registry: registry, model_name: "beta:Qwen3-14B")
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "beta:Qwen3-14B", working_directory: Dir.pwd)
    session.thinking = :minimal
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
    ui.engine.session = session
    changes = [
      Samagotchi::ModelSwitchEffects::Change.new(line: "thinking changed", thinking: :low),
      Samagotchi::ModelSwitchEffects::Change.new(line: "budget changed", budget_tokens: 128_000)
    ]
    effects = Samagotchi::ModelSwitchEffects::EffectSet.new(changes.map(&:line), changes)
    allow(Samagotchi::ModelSwitchEffects).to receive(:for).and_return(effects)
    allow(ui.engine).to receive(:announce_model_switch_effects)
    allow(session).to receive(:save)

    ui.send(:fit_new_session_to_flag_model, session)

    expect(session.thinking).to eq(:low)
    expect(session.llm_context.budget_tokens).to eq(128_000)
    expect(ui.engine).to have_received(:announce_model_switch_effects).with(changes.map(&:line))
    expect(session).to have_received(:save)
  end
end
