# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_commands"
require "samagotchi/engine"
require "samagotchi/turn_flow"

RSpec.describe "Switching model aliases" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "remote" => { host: "remote.test", port: 443, api: :openai, remote: true }
    })
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "remote:example", working_directory: Dir.pwd).tap do |s|
      s.model_typed = "fast"
      s.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello", thinking: "reasoning" }]
    end
  end
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "remote:example", model_typed: "fast") }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                    default_model: nil, save: ->(_session) {})
  end
  let(:events) { [] }

  before do
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("fast" => "remote:example", "slow" => "remote:example")
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    engine.session = session
    engine.subscribe(observer: ->(event) { events << event })
  end

  def models(fast, slow)
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "fast" => Samagotchi::ModelSettings.new(**fast), "slow" => Samagotchi::ModelSettings.new(**slow)
    )
  end

  it "asks before an effective effort change and marks the confirmed alias switch" do
    models({ thinking: :low }, { thinking: :high })

    asked = commands.run("/model slow")
    expect(asked.confirm.line).to eq("/model slow --yes")
    expect(engine.typed_model_name).to eq("fast")
    expect(commands.run("/model slow --yes").changed).to eq([:model])
    expect(events.select { |event| event[:type] == :hook_notice }.last[:text]).to include("fast → slow")
  end

  it "does not ask when sampling makes the effective effort the same" do
    models({ thinking: :low, sampling: { reasoning_effort: "low" } },
           { thinking: :high, sampling: { reasoning_effort: "low" } })

    expect(commands.run("/model slow").confirm).to be_nil
    expect(engine.typed_model_name).to eq("slow")
  end

  it "asks when a history change rewrites an earlier thought, but not when the levels match" do
    models({ reasoning_history: :all }, { reasoning_history: :turn })
    expect(commands.run("/model slow").confirm).not_to be_nil

    models({ reasoning_history: :all }, { reasoning_history: :all })
    expect(commands.run("/model slow").confirm).to be_nil
  end

  it "does not ask for a history change when no earlier thought would change" do
    session.messages.last.delete(:thinking)
    models({ reasoning_history: :all }, { reasoning_history: :turn })

    expect(commands.run("/model slow").confirm).to be_nil
  end

  it "marks a change of alias even when the effective settings are identical" do
    models({ thinking: :low, reasoning_history: :all }, { thinking: :low, reasoning_history: :all })

    expect(commands.run("/model slow").confirm).to be_nil
    expect(events.select { |event| event[:type] == :hook_notice }.last[:text]).to include("fast → slow")
  end

  it "does not ask before the first model reply" do
    session.messages.pop
    models({ thinking: :low }, { thinking: :high })

    expect(commands.run("/model slow").confirm).to be_nil
  end
end
