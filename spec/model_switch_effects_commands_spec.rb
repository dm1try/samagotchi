# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_commands"
require "samagotchi/engine"
require "samagotchi/turn_flow"

RSpec.describe "Model switch effects in session commands" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "remote" => { host: "remote.test", port: 443, api: :openai, remote: true }
    })
  end
  let(:model_info) do
    Samagotchi::LLM::ModelInfo.new(
      id: "target", context_window: 128_000, supports_tools: nil,
      raw: { "reasoning" => { "supported_efforts" => %w[low high], "mandatory" => true } }
    )
  end
  let(:adapter) { registry.adapter_for(registry.resolve("remote:current").entry) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "remote:current", working_directory: Dir.pwd)
  end
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "remote:current") }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                    default_model: nil, save: ->(saved_session) { saved << saved_session })
  end
  let(:saved) { [] }
  let(:events) { [] }

  before do
    adapter.store_models!([model_info])
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    engine.session = session
    engine.subscribe(observer: ->(event) { events << event })
  end

  it "saves the /model's model with a setting changed after it" do
    commands.run("/model remote:target --yes")
    session.model_name = "remote:current"
    commands.run("/thinking high --yes")

    expect([session.model_name, session.thinking]).to eq(["remote:target", :high])
  end

  it "asks in a fresh session and Apply writes the advertised thinking and budget changes" do
    session.thinking = :minimal
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    asked = commands.run("/model remote:target")

    expect(asked.confirm).not_to be_nil
    expect(asked.output).to include("minimal isn't offered by remote:target; your thinking minimal becomes low")
    expect(asked.output).to include("your budget 200K becomes 128K, remote:target's window")
    expect([engine.effective_model_name, session.thinking, session.llm_context.budget_tokens, saved]).to eq(
      ["remote:current", :minimal, 200_000, []]
    )

    applied = commands.run("/model remote:target --yes")

    expect(applied.changed).to eq([:model])
    expect(session.thinking).to eq(:low)
    expect(session.llm_context.budget_tokens).to eq(128_000)
    expect(saved).to eq([session])
    notices = events.select { |event| event[:type] == :hook_notice }.map { |event| event[:text] }
    expect(notices).to include(
      "minimal isn't offered by remote:target; your thinking minimal becomes low",
      "your budget 200K becomes 128K, remote:target's window"
    )
  end

  it "writes the lowest effort when off is confirmed on a model that always thinks" do
    session.thinking = :off

    asked = commands.run("/model remote:target")
    expect(asked.output).to include("remote:target always thinks; your thinking off becomes low (its lowest)")

    commands.run("/model remote:target --yes")
    expect(session.thinking).to eq(:low)
  end

  it "does not ask or add an effects line for model-default values" do
    result = commands.run("/model remote:target")

    expect(result.confirm).to be_nil
    expect(result.output).not_to include("always thinks", "budget", "cleared")
    expect([session.thinking, session.llm_context]).to eq([nil, nil])
  end

  it "applies a non-asking switch and posts each change as a notice" do
    session.thinking = :minimal
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    result = commands.run("/model remote:target", confirm: false)

    expect(result.changed).to eq([:model])
    expect(session.thinking).to eq(:low)
    expect(session.llm_context.budget_tokens).to eq(128_000)
    notices = events.select { |event| event[:type] == :hook_notice }.map { |event| event[:text] }
    expect(notices).to include(
      "minimal isn't offered by remote:target; your thinking minimal becomes low",
      "your budget 200K becomes 128K, remote:target's window"
    )
  end
end
