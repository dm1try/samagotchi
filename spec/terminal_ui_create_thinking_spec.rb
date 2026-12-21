# frozen_string_literal: true

require "tmpdir"
require "samagotchi/terminal_ui"

RSpec.describe Samagotchi::TerminalUI, "one-shot create thinking with a model alias" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "alpha" => { host: "alpha.test", port: 1111, api: :openai, remote: true }
    })
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "alpha:current", working_directory: Dir.pwd)
  end

  around do |example|
    Dir.mktmpdir("one-shot-create-thinking") do |dir|
      with_env("XDG_STATE_HOME" => dir, "SAMAGOTCHI_DEFAULT_MODEL" => "alpha:current") { example.run }
    end
  end

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("slow" => "alpha:gemma-small")
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "slow" => Samagotchi::ModelSettings.new(thinking: :high)
    )
    allow(registry).to receive(:probe_models).and_return([])
  end

  def run_one_shot(ui)
    allow(ui).to receive(:run_one_shot_turn)
    ui.run
    ui.engine.session
  end

  it "keeps --thinking high on a fresh alias create, without a clearing line" do
    ui = described_class.new(host_registry: registry, model_name: "slow", thinking: "high", prompt: "hi")
    created = nil

    expect { created = run_one_shot(ui) }.not_to output(/cleared/).to_stderr
    expect(created.thinking).to eq(:high)
  end

  it "clears a resumed session's thinking when --model picks an alias with its own level" do
    session.save
    ui = described_class.new(host_registry: registry, session_id: session.id,
                             model_name: "slow", thinking: "high", prompt: "next")

    expect { run_one_shot(ui) }.to output(include("session thinking high cleared: slow sets high")).to_stderr
    expect(ui.engine.session.thinking).to be_nil
  end
end
