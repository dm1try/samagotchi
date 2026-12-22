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

  # The change lines the conversation gets (hook "model" notices).
  def said
    @said ||= [].tap do |lines|
      engine.subscribe(observer: ->(event) { lines << event[:text] if event[:type] == :hook_notice && event[:hook] == "model" })
    end
  end

  def add_images
    session.thinking = nil
    session.messages = [
      { role: "user", content: "look", images: [{ name: "one.png" }] },
      { role: "tool_response", content: "read", images: [{ name: "two.png" }] },
      { role: "model", content: "ignored", images: [{ name: "ignored.png" }] }
    ]
  end

  it "asks about historical images from a cold text-only list and posts the line on Apply" do
    add_images
    stub_models(body: JSON.dump("data" => [{ "id" => "text-only", "input_modalities" => ["text"] }]))
    said
    line = "openrouter:text-only can't see images (host openrouter lists text-only as text-only): " \
           "the 2 images in this conversation will be sent as text lines saying 'not sent'."

    asked = commands.run("/model openrouter:text-only")
    expect(asked.confirm).not_to be_nil
    expect(asked.output).to include(line)
    expect(a_request(:get, models_url)).to have_been_made.once

    commands.run("/model openrouter:text-only --yes")
    expect(said).to include(line)
    expect([session.thinking, session.llm_context]).to eq([nil, nil])
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  it "does not retry a failed image listing on Apply" do
    add_images
    stub_models(status: 500, body: "down")

    said
    first = commands.run("/model openrouter:text-only")
    commands.run("/model openrouter:text-only --yes")

    expect(first.output).not_to include("can't see images")
    expect(said.grep(/can't see images/)).to be_empty
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  it "does not ask an unprimed adapter for a model list" do
    add_images
    adapter = registry.adapter_for(registry.resolve("openrouter:current").entry)
    allow(registry).to receive(:respond_to?).and_call_original
    allow(registry).to receive(:respond_to?).with(:probe_models).and_return(false)
    expect(adapter).not_to receive(:image_input)

    expect(commands.run("/model openrouter:text-only").output).not_to include("can't see images")
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "treats a native host with unanswered props as unknown" do
    add_images
    native = Samagotchi::HostRegistry.new(hosts_config: {
      "openrouter" => { host: "openrouter.test", port: 443, api: :openai, remote: true },
      "native" => { host: "native.test", port: 8080 }
    })
    native_engine = Samagotchi::Engine.new(host_registry: native, model_name: "openrouter:current")
    native_engine.session = session

    effects = Samagotchi::ModelSwitchEffects.for(native_engine, "native:text-only")

    expect(effects).to be_empty
  end

  describe "a model whose provider refused images" do
    let(:retry_line) do
      "openrouter:current refused images at 00:58: the 2 images in this conversation will be sent as images again."
    end

    before do
      add_images
      said
      stub_models(body: JSON.dump("data" => [{ "id" => "current" }, { "id" => "other" },
                                             { "id" => "text-only", "input_modalities" => ["text"] }]))
    end

    def refuse(ref) = engine.instance_variable_get(:@vision_refusals).remember(ref, at: Time.new(2026, 12, 22, 0, 58))

    it "asks before trying them again on the same model, and says it once in the conversation" do
      refuse("openrouter:current")

      asked = commands.run("/model openrouter:current")
      expect(asked.confirm&.body).to eq("#{retry_line}\nNothing has changed yet.")
      expect(said).to be_empty

      applied = commands.run("/model openrouter:current --yes")
      expect(said).to eq([retry_line])
      expect(applied.output).to start_with("runtime model set to openrouter:current")
      expect(applied.output).not_to include("refused images")
      expect(commands.run("/model openrouter:current").confirm).to be_nil
    end

    it "says one image in the singular" do
      session.messages = session.messages.first(1)
      refuse("openrouter:current")

      expect(commands.run("/model openrouter:current").output)
        .to include("the 1 image in this conversation will be sent as an image again.")
    end

    it "names the refusal and the cache cost on the way back from another model" do
      session.messages += [{ role: "model", content: "a reply" }]
      refuse("openrouter:current")
      commands.run("/model openrouter:other --yes")

      expect(commands.run("/model openrouter:current").output).to include(retry_line, "reads the whole conversation again")
    end

    it "doesn't say images turn into text lines when they already are, and doesn't list for the current model" do
      session.messages = session.messages.first(1)
      refuse("openrouter:current")
      allow(Samagotchi::ModelSettings).to receive(:all).and_return("text-only" => Samagotchi::ModelSettings.new(vision: false))

      expect(commands.run("/model openrouter:text-only").confirm).to be_nil
      commands.run("/model openrouter:text-only --yes")

      expect(said.grep(/in this conversation/)).to be_empty
      expect(a_request(:get, models_url)).not_to have_been_made
    end

    it "says the model can't see images, not that they go again, when it is known to be text-only" do
      refuse("openrouter:text-only")

      output = commands.run("/model openrouter:text-only").output

      expect(output).to include("can't see images (host openrouter lists text-only as text-only)")
      expect(output).not_to include("refused images at")
    end

    it "says and asks nothing without images in the conversation" do
      session.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
      refuse("openrouter:current")

      expect(commands.run("/model openrouter:current").confirm).to be_nil
      commands.run("/model openrouter:current --yes")
      expect(said).to be_empty
    end
  end

  it "uses a configured no without network and skips a no-to-no switch" do
    add_images
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "text-only" => Samagotchi::ModelSettings.new(vision: false),
      "current" => Samagotchi::ModelSettings.new(vision: true)
    )

    asked = commands.run("/model openrouter:text-only")
    expect(asked.output).to include("models: text-only sets vision: false", "the 2 images")
    expect(a_request(:get, models_url)).not_to have_been_made

    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "text-only" => Samagotchi::ModelSettings.new(vision: false),
      "current" => Samagotchi::ModelSettings.new(vision: false)
    )
    expect(commands.run("/model openrouter:text-only").output).not_to include("can't see images")
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "does not count the previous conversation for a continuation" do
    add_images
    allow(Samagotchi::ModelSettings).to receive(:all).and_return("text-only" => Samagotchi::ModelSettings.new(vision: false))

    expect(Samagotchi::ModelSwitchEffects.for_session(session, "openrouter:text-only", registry: registry)).to be_empty
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "gets a cold target list once for the confirm and reuses it on Apply" do
    stub_models
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

    asked = commands.run("/model openrouter:mistral-5-flash")

    expect(asked.confirm).not_to be_nil
    expect(asked.output).to include("openrouter:mistral-5-flash always thinks; your thinking off becomes low (its lowest)")
    expect(asked.output).to include("your budget 200K becomes 128K, openrouter:mistral-5-flash's window")
    expect(a_request(:get, models_url)).to have_been_made.once

    said
    applied = commands.run("/model openrouter:mistral-5-flash --yes")

    expect(said.last(2)).to eq(["openrouter:mistral-5-flash always thinks; your thinking off becomes low (its lowest)",
                                "your budget 200K becomes 128K, openrouter:mistral-5-flash's window"])
    expect(applied.output).to eq("runtime model set to openrouter:mistral-5-flash; thinking: low (session)")
    expect(applied.changed).to eq([:model])
    expect(session.thinking).to eq(:low)
    expect(session.llm_context.budget_tokens).to eq(128_000)
    expect(a_request(:get, models_url)).to have_been_made.once
  end

  it "keeps the budget line when the session's own thinking already fits" do
    stub_models
    session.thinking = :low
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
    line = "your budget 200K becomes 128K, openrouter:mistral-5-flash's window"

    expect(commands.run("/model openrouter:mistral-5-flash").output).to include(line)
    commands.run("/model openrouter:mistral-5-flash --yes")

    expect([session.thinking, session.llm_context.budget_tokens]).to eq([:low, 128_000])
  end

  it "keeps the image line and the budget line when the session's own thinking already fits" do
    add_images
    session.thinking = :low
    session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
    stub_models(body: JSON.dump("data" => [{ "id" => "text-only", "context_length" => 128_000,
                                             "input_modalities" => ["text"],
                                             "reasoning" => { "supported_efforts" => %w[low high] } }]))

    asked = commands.run("/model openrouter:text-only")

    expect(asked.output).to include("the 2 images in this conversation", "your budget 200K becomes 128K")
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

      ui.send(:fit_new_session_to_flag_model, flag_session)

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

  describe "a window only the config gives" do
    let(:native) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "openrouter" => { host: "openrouter.test", port: 443, api: :openai, remote: true, window_tokens: 128_000 },
        "native" => { host: "native.test", port: 8080, window_tokens: 32_000 }
      })
    end
    let(:engine) { Samagotchi::Engine.new(host_registry: native, model_name: "openrouter:current") }

    before { session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000) }

    it "fits the budget to a native host's window, with no request and the thinking level kept" do
      expect(commands.run("/model native:small").output).to include("your budget 200K becomes 32K, native:small's window")
      commands.run("/model native:small --yes")

      expect([session.thinking, session.llm_context.budget_tokens]).to eq([:off, 32_000])
      expect(a_request(:get, %r{native.test:8080/(v1/)?models})).not_to have_been_made
    end

    it "fits the budget when the host's list can't be read, and leaves the thinking level" do
      stub_models(status: 500, body: "down")

      expect(commands.run("/model openrouter:other").output).to include("your budget 200K becomes 128K, openrouter:other's window")
      commands.run("/model openrouter:other --yes")

      expect([session.thinking, session.llm_context.budget_tokens]).to eq([:off, 128_000])
    end
  end

  describe "a host with no window configured whose list gives nothing" do
    let(:registry) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "openrouter" => { host: "openrouter.test", port: 443, api: :openai, remote: true }
      })
    end

    it "keeps the fallback and backs off after a failed list" do
      stub_models(status: 500, body: "down")
      session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

      said
      first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
      second = commands.run("/model openrouter:other", confirm: false)

      expect([first.status, second.status]).to eq(%i[ok ok])
      expect(said.grep(/always thinks|budget/)).to be_empty
      expect(session.thinking).to eq(:off)
      expect(session.llm_context.budget_tokens).to eq(200_000)
      expect(a_request(:get, models_url)).to have_been_made.once
    end

    it "computes nothing for an empty list and backs off too" do
      stub_models(body: JSON.dump("object" => "list", "has_more" => false, "data" => []))
      session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)

      said
      first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
      second = commands.run("/model openrouter:other", confirm: false)

      expect([first.status, second.status]).to eq(%i[ok ok])
      expect(said.grep(/always thinks|budget/)).to be_empty
      expect(session.thinking).to eq(:off)
      expect(session.llm_context.budget_tokens).to eq(200_000)
      expect(a_request(:get, models_url)).to have_been_made.once
    end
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
        said
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Timeout.timeout(5) do # timeout-ok: the fake host never answers; bound the probe
          first = commands.run("/model openrouter:mistral-5-flash", confirm: false)
          second = commands.run("/model openrouter:other", confirm: false)
        end
        wait_for("the hanging model-list request") { server.requests.any? { |request| request.path == "/v1/models" } }

        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
        expect([first.status, second.status]).to eq(%i[ok ok])
        expect(said.grep(/always thinks/)).to be_empty
        expect(session.thinking).to eq(:off)
        expect(server.requests.count { |request| request.path == "/v1/models" }).to eq(1)
      end
    end
  end
end
