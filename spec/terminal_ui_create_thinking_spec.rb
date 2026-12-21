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

  def resumed(**options)
    session.thinking = :low
    session.save
    described_class.new(host_registry: registry, session_id: session.id, model_name: "slow", prompt: "next", **options)
  end

  it "clears a resumed session's thinking for this run when --model picks an alias with its own level" do
    ui = resumed

    expect { run_one_shot(ui) }.to output(include("session thinking low cleared: slow sets high (this run only)")).to_stderr
    expect([ui.engine.thinking_override, ui.engine.turn_thinking]).to eq([nil, :high])
    expect(ui.engine.session.thinking).to eq(:low)
  end

  it "keeps the level typed now over the alias's own on a resume" do
    ui = resumed(thinking: "medium")

    expect { run_one_shot(ui) }.not_to output(/cleared/).to_stderr
    expect([ui.engine.turn_thinking, ui.engine.session.thinking]).to eq(%i[medium medium])
  end
end
