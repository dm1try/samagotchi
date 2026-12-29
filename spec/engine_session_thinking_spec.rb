# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/thinking_command"

# The session's own thinking level (Session#thinking) in the Engine: first
# in the level a turn runs at, named in /model's summary, kept by /model,
# and carried by a plugin's fork (Plugin::Host#setup).
RSpec.describe Samagotchi::Engine, "session thinking level" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: { "box" => { host: "box.test", port: 8080, thinking: :high },
                                                 "oai" => { host: "oai.test", port: 8000, api: :openai },
                                                 "cloud" => { host: "api.example.com", api: :openai, remote: true } })
  end
  let(:engine) { described_class.new(host_registry: registry, model_name: "box:qwen-small", profile: "qwen36") }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "box:qwen-small", working_directory: Dir.pwd) }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(Samagotchi::ModelSettings).to receive(:all).and_return({})
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
  end

  after { ENV.delete("SAMAGOTCHI_THINKING_LEVEL") }

  def turn_level = engine.turn_thinking

  it "puts the session's own level over the process default and the host's" do
    engine.session = session
    expect([turn_level, engine.thinking_summary]).to eq([:high, "high (hosts.box)"])

    ENV["SAMAGOTCHI_THINKING_LEVEL"] = "off"
    expect([turn_level, engine.thinking_summary]).to eq([:off, "off (SAMAGOTCHI_THINKING_LEVEL)"])

    engine.thinking_override = :low
    expect([turn_level, engine.thinking_summary]).to eq([:low, "low (session)"])
    expect(engine.thinking_explained.summary).to eq(level: "low", source: "session", own: "low")
    expect(session.thinking).to eq(:low)

    engine.thinking_override = nil
    expect(engine.thinking_summary).to eq("off (SAMAGOTCHI_THINKING_LEVEL)")
  end

  it "keeps the session's level across /model" do
    engine.session = session
    engine.thinking_override = :medium
    engine.switch_model!("oai:gpt-x")

    expect(engine.thinking_summary).to eq("medium (session)")
  end

  it "carries the level and its source in both snapshots: /stats's and the web's" do
    engine.session = session
    engine.thinking_override = :low

    expect(engine.stats_snapshot[:thinking]).to eq(level: "low", source: "session", own: "low")
    expect(engine.session_state_snapshot[:thinking]).to eq(level: "low", source: "session", own: "low")
  end

  it "does not list models while a worker snapshot or /thinking reads the level" do
    engine.switch_model!("oai:gpt-x")
    adapter = registry.adapter_for(registry.find_entry("oai"))
    allow(adapter).to receive(:list_models).and_raise("unexpected model-list GET")
    command = Samagotchi::ThinkingCommand.new(engine: engine, save: ->(_) {})

    expect(engine.session_state_snapshot[:thinking]).to eq(level: "default", source: nil, own: nil)
    expect(command.run("")).to match([start_with("thinking: default"), false, nil])
    expect(adapter).not_to have_received(:list_models)
  end

  it "names what a level change costs the prompt cache: the tail on Qwen, the whole prompt on a local Gemma, the provider's on a remote host" do
    expect(engine.thinking_cache_cost).to eq(:tail)
    engine.switch_model!("oai:qwen-x")
    expect(engine.thinking_cache_cost).to eq(:tail)
    engine.switch_model!("oai:gemma-x")
    expect(engine.thinking_cache_cost).to eq(:full)
    engine.switch_model!("cloud:gpt-x")
    expect(engine.thinking_cache_cost).to eq(:provider)
  end

  it "has no level of its own to set without a session" do
    expect(engine.thinking_override).to be_nil
    expect { engine.thinking_override = :low }.to raise_error(ArgumentError, "no session yet")
  end

  it "hands a plugin's fork the session's own setup, thinking, toolkit, parent_answers and pins included" do
    override = Samagotchi::LLMContextOverride.new(strategy: [:stale])
    session.llm_context = override
    session.thinking = :off
    session.parent_answers = "standard"
    session.working_set_pins = [{ "kind" => "memory", "key" => "notes" }]
    engine.session = session

    expect(engine.send(:plugin_host).setup.call)
      .to eq(Samagotchi::SessionSetup.new(llm_context: override, thinking: :off, toolkit: Samagotchi::Toolkit.new(name: "full"),
                                          toolkit_origin: "inherited", bundles_out: [],
                                          parent_answers: "standard", working_set_pins: [{ "kind" => "memory", "key" => "notes" }]))
  end
end
