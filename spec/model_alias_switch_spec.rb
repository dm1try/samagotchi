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
  # The lines the switch left in the conversation.
  let(:said) { events.filter_map { |event| event[:text] if event[:type] == :hook_notice } }

  before do
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("fast" => "remote:example", "slow" => "remote:example")
    allow(registry).to receive(:probe_models).and_return([])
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

  it "recognizes a host-qualified alias using the worker's host registry" do
    models({ thinking: :low }, { thinking: :high })

    expect(commands.run("/model remote:slow").confirm).not_to be_nil
    commands.run("/model remote:slow --yes")
    expect(engine.session_state_snapshot).to include(model_name: "remote:example", model_alias: "remote:slow")
  end

  it "does not ask when sampling makes the effective effort the same" do
    models({ thinking: :low, sampling: { reasoning_effort: "low" } },
           { thinking: :high, sampling: { reasoning_effort: "low" } })

    expect(commands.run("/model slow").confirm).to be_nil
    expect(engine.typed_model_name).to eq("slow")
  end

  it "does not ask when two levels map to the same effort on the cached list" do
    models({ thinking: :xhigh }, { thinking: :max })
    adapter = registry.adapter_for(registry.resolve("remote:example").entry)
    adapter.store_models!([])

    expect(commands.run("/model slow").confirm).to be_nil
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

  it "clears the session's thinking only after confirming an explicitly picked alias with thinking" do
    session.thinking = :low
    models({ thinking: :low }, { thinking: :high })

    expect(commands.run("/model slow").confirm).not_to be_nil
    expect(session.thinking).to eq(:low)
    result = commands.run("/model slow --yes")
    expect(session.thinking).to be_nil
    expect(said.last).to eq("session thinking low cleared: slow sets high")
    expect(result.output).not_to include("cleared")
    expect(engine.turn_thinking).to eq(:high)
  end

  it "keeps the session's thinking for a plain model or alias without its own thinking" do
    session.thinking = :low
    models({ thinking: :high }, {})

    commands.run("/model slow --yes")
    expect(session.thinking).to eq(:low)
    commands.run("/model remote:example --yes")
    expect(session.thinking).to eq(:low)
  end

  it "asks before clearing thinking when the user explicitly picks the current alias" do
    session.thinking = :low
    models({ thinking: :high }, {})

    expect(commands.run("/model fast").confirm).not_to be_nil
    expect(session.thinking).to eq(:low)
    commands.run("/model fast --yes")
    expect(session.thinking).to be_nil
  end

  it "still follows the process thinking override after clearing the session" do
    session.thinking = :low
    models({ thinking: :low }, { thinking: :high })

    with_env("SAMAGOTCHI_THINKING_LEVEL" => "medium") do
      commands.run("/model slow --yes")
      expect(engine.turn_thinking).to eq(:medium)
      expect(session.thinking).to be_nil
      expect(said.last).to include("session thinking low cleared: slow sets high",
                                   "medium (SAMAGOTCHI_THINKING_LEVEL) overrides the alias")
    end
  end

  it "still follows chi web's thinking override after clearing the session" do
    session.thinking = :low
    models({ thinking: :low }, { thinking: :high })
    Samagotchi::Config.reload!(cli_overrides: { "thinking.level" => "off" })

    commands.run("/model slow --yes")
    expect(engine.turn_thinking).to eq(:off)
    expect(session.thinking).to be_nil
    expect(said.last).to include("session thinking low cleared: slow sets high",
                                 "off (--thinking) overrides the alias")
  ensure
    Samagotchi::Config.reload!(cli_overrides: {})
  end

  it "pins a switched alias while Continue can still follow its retarget" do
    dir = Dir.mktmpdir("model-alias-pin")
    with_config_home(dir) do
      path = File.join(dir, "samagotchi", "config.yml")
      File.write(path, "model_aliases:\n  fast: remote:example\n")
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_call_original

      commands.run("/model fast --yes")

      expect([session.model_name, session.model_typed, session.model_alias])
        .to eq(["remote:example", "fast", "fast"])
      expect(engine.session_state_snapshot).to include(model_name: "remote:example", model_alias: "fast")
      model_key = engine.model_key

      File.write(path, "model_aliases:\n  fast: remote:other\n")

      expect(engine.effective_model_ref).to eq("remote:example")
      expect(engine.model_key).to eq(model_key)
    end
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end

  it "keeps a plain alias pinned when a setup save follows its retarget" do
    dir = Dir.mktmpdir("model-alias-setup-save")
    with_config_home(dir) do
      path = File.join(dir, "samagotchi", "config.yml")
      File.write(path, "model_aliases:\n  small: remote:example\n")
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_call_original

      commands.run("/model small --yes")
      File.write(path, "model_aliases:\n  small: remote:other\n")
      commands.run("/thinking low --yes")

      expect([session.model_name, session.model_typed]).to eq(["remote:example", "small"])
    end
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end

  it "resumes a chain alias without applying its inner alias again after a setup save" do
    dir = Dir.mktmpdir("model-alias-chain-resume")
    with_config_home(dir) do
      path = File.join(dir, "samagotchi", "config.yml")
      File.write(path, "model_aliases:\n  a: b\n  b: main:x\n")
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_call_original

      chain_registry = Samagotchi::HostRegistry.new(hosts_config: {
        "main" => { host: "main.test", port: 443, api: :openai, remote: true }
      })
      chain_engine = Samagotchi::Engine.new(host_registry: chain_registry, model_name: "main:x", model_typed: "b")
      chain_session = Samagotchi::Session.new_session(mode: "assist", model_name: "main:x", working_directory: Dir.pwd)
      chain_session.model_typed = "b"
      chain_session.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
      chain_engine.session = chain_session
      chain_commands = Samagotchi::SessionCommands.new(
        engine: chain_engine, turn_flow: Samagotchi::TurnFlow.new(engine: chain_engine),
        default_model: nil, save: ->(_session) {}
      )

      chain_commands.run("/model a --yes")
      chain_commands.run("/thinking low --yes")
      resumed_engine = Samagotchi::Engine.new(host_registry: chain_registry, model_name: chain_session.model_name,
                                              model_typed: chain_session.model_typed)

      expect(resumed_engine.effective_model_ref).to eq("b")
    end
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end
end
