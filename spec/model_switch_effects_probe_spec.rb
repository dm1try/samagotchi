# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "samagotchi/session_commands"
require "samagotchi/engine"
require "samagotchi/turn_flow"
require "samagotchi/terminal_ui"
require_relative "support/fake_provider_server"

RSpec.describe "Model switch effects target listing" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "openrouter" => { host: "openrouter.test", port: 443, api: :openai, remote: true, window_tokens: 128_000 }
    })
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "openrouter:current", working_directory: Dir.pwd)
  end
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "openrouter:current") }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                    default_model: nil, save: ->(_) {})
  end
  let(:models_url) { "http://openrouter.test:443/v1/models" }
  let(:models_body) do
    JSON.dump(
      "object" => "list", "has_more" => false,
      "data" => [{ "id" => "mistral-5-flash", "context_length" => 128_000,
                   "reasoning" => { "mandatory" => true, "supported_efforts" => %w[low high] } }]
    )
  end

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    session.thinking = :off
    session.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
    engine.session = session
  end

  def stub_models(status: 200, body: models_body)
    stub_request(:get, models_url).to_return(status: status, body: body)
  end

  it "gets a cold target list once for the confirm and reuses it on Apply" do
    stub_models
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    asked = commands.run("/model openrouter:mistral-5-flash")

    expect(asked.confirm).not_to be_nil
    expect(asked.output).to include("openrouter:mistral-5-flash always thinks; your thinking off becomes low (its lowest)")
    expect(asked.output).to include("your budget 200K becomes 128K, openrouter:mistral-5-flash's window")
    expect(a_request(:get, models_url)).to have_been_made.once

    applied = commands.run("/model openrouter:mistral-5-flash --yes")

    expect(applied.changed).to eq([:model])
    expect(session.thinking).to eq(:low)
    expect(session.llm_context.budget_tokens).to eq(128_000)
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  it "probes once for a TerminalUI --model flag" do
    stub_models
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "openrouter:current") do
      ui = Samagotchi::TerminalUI.new(host_registry: registry, model_name: "openrouter:mistral-5-flash")
      flag_session = Samagotchi::Session.new_session(mode: "assist", model_name: "openrouter:mistral-5-flash",
                                                     working_directory: Dir.pwd)
      flag_session.thinking = :off
      ui.engine.session = flag_session
      allow(flag_session).to receive(:save)

      ui.send(:apply_flag_model_switch_effects, flag_session)

      expect(flag_session.thinking).to eq(:low)
      expect(a_request(:get, models_url)).to have_been_made.once
    end
  end

  it "makes no list request when the session has no own values" do
    stub_models
    session.thinking = nil
    session.llm_context = nil
    session.messages = []

    result = commands.run("/model openrouter:mistral-5-flash")

    expect(result.confirm).to be_nil
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "keeps the fallback and backs off after a failed list" do
    stub_models(status: 500, body: "down")
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
    second = commands.run("/model openrouter:other", confirm: false)

    expect([first.status, second.status]).to eq(%i[ok ok])
    expect(first.output).not_to include("always thinks")
    expect(first.output).not_to include("budget")
    expect(second.output).not_to include("always thinks")
    expect(second.output).not_to include("budget")
    expect(session.thinking).to eq(:off)
    expect(session.llm_context.budget_tokens).to eq(200_000)
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  it "computes nothing for an empty list and backs off too" do
    stub_models(body: JSON.dump("object" => "list", "has_more" => false, "data" => []))
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
    second = commands.run("/model openrouter:other", confirm: false)

    expect([first.status, second.status]).to eq(%i[ok ok])
    expect(first.output).not_to include("always thinks")
    expect(first.output).not_to include("budget")
    expect(second.output).not_to include("always thinks")
    expect(second.output).not_to include("budget")
    expect(session.thinking).to eq(:off)
    expect(session.llm_context.budget_tokens).to eq(200_000)
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  context "with a hanging target host" do
    let(:server) { FakeProviderServer.start }
    let(:registry) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "openrouter" => { url: server.base_url, api: :openai, remote: true }
      })
    end

    after { server&.stop }

    it "bounds the probe and backs off after the timeout" do
      FakeProviderServer.without_webmock do
        server.default("/v1/models", sse: [], hold: true)
        first = second = nil
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Timeout.timeout(5) do # timeout-ok: the fake host never answers; bound the probe
          first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
          second = commands.run("/model openrouter:other", confirm: false)
        end
        wait_for("the hanging model-list request") { server.requests.any? { |request| request.path == "/v1/models" } }

        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
        expect([first.status, second.status]).to eq(%i[ok ok])
        expect(first.output).not_to include("always thinks")
        expect(second.output).not_to include("always thinks")
        expect(session.thinking).to eq(:off)
        expect(server.requests.count { |request| request.path == "/v1/models" }).to eq(1)
      end
    end
  end
end
