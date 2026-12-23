# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"
require "samagotchi/plugin/context"
require "samagotchi/broadcast/triage_model"
require "samagotchi/broadcast/triage"
require_relative "support/fake_provider_server"

# Side requests on a served model (ServedRef: main:served, a bare served):
# ctx.ask_model, the idle recap and a broadcast's triage ask the id the host
# lists now, never the word `served`, and a host that swapped models (its
# not-served 404) is re-listed and asked once more.
RSpec.describe "Side requests on a served model" do
  around do |example|
    FakeProviderServer.without_webmock do
      Dir.mktmpdir("served-side") { |state| with_env("XDG_STATE_HOME" => state) { example.run } }
    end
  end

  let(:server) { FakeProviderServer.start }
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: { "main" => { url: server.base_url, api: :openai } })
  end

  before { allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil) }
  after { server.stop }

  def serve_models(*ids) = server.default("/v1/models", json: { "object" => "list", "data" => ids.map { |id| { "id" => id } } })

  def answer(text = "ok.") = server.enqueue("/v1/chat/completions", json: { choices: [{ message: { content: text }, finish_reason: "stop" }] })

  def not_served = server.enqueue("/v1/chat/completions", status: 404, body: FakeProviderServer.fixture("splash_not_served.json"))

  def asked = server.requests.select { |request| request.path == "/v1/chat/completions" }.map { |request| request.json["model"] }

  def listings = server.requests.count { |request| request.path == "/v1/models" }

  def context(engine) = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: engine.send(:plugin_host))

  describe "ctx.ask_model" do
    it "asks the session's served model by the id listed, and once more with the new id after a swap" do
      serve_models("q4")
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "main:served")
      answer
      expect(context(engine).ask_model(messages: [], prompt: "q?")).to eq("ok.")

      registry.invalidate_served!("main:served")
      serve_models("q4")
      registry.refresh_served!("main:served")
      serve_models("q8")
      not_served
      answer("again.")
      logged = []
      allow(Samagotchi::Log).to receive(:info) { |tag, event, **fields| logged << [event, fields] if tag == :plugins }
      expect(context(engine).ask_model(messages: [], prompt: "q?")).to eq("again.")
      expect(logged.assoc("ask_model_not_served").last).to include(model_configured: "main:served", was: "q4", now: "q8")
      expect(logged.assoc("ask_model").last).to include(model: "q8", model_configured: "main:served")
      expect(asked).to eq(%w[q4 q4 q8])
    end

    it "takes a bare served for model:, and asks an explicit id once" do
      serve_models("q8")
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "main:declared-x")
      answer
      context(engine).ask_model(messages: [], prompt: "q?", model: "served")
      expect(asked).to eq(%w[q8])

      not_served
      expect { context(engine).ask_model(messages: [], prompt: "q?", model: "main:q4") }.to raise_error(StandardError)
      expect(asked).to eq(%w[q8 q4])
    end

    it "never sends the word when the host lists several models" do
      serve_models("a", "b")
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "main:served")
      expect { context(engine).ask_model(messages: [], prompt: "q?") }.to raise_error(StandardError, /lists 2 models/)
      expect(asked).to be_empty
    end
  end

  describe "the idle recap", :recap do
    def recap_engine(recap) = Samagotchi::Engine.new(host_registry: registry, model_name: "main:declared-x", recap: recap)

    it "is resolved at each attempt for recap.model: main:served (never frozen at build), from the id last listed" do
      serve_models("q4")
      engine = recap_engine({ model: "main:served" })
      registry.refresh_served!("main:served")
      expect(engine.recap.target.model).to eq("q4")

      serve_models("q8")
      registry.refresh_served!("main:served")
      expect(engine.recap.target.model).to eq("q8")
    end

    it "resolves a bare served on recap.host_ref's host, and an attempt makes no request" do
      serve_models("q4")
      engine = recap_engine({ host_ref: "main", model: "served" })
      registry.refresh_served!("served", host: "main")
      before = listings
      expect(engine.recap.target).to have_attributes(model: "q4", base_url: server.base_url)
      expect(listings).to eq(before)
    end

    it "asks once more with the new id when the host refused the recap's model as not served" do
      serve_models("q4")
      engine = recap_engine({ model: "main:served" })
      engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "main:declared-x", working_directory: Dir.pwd).tap do |session|
        session.messages = [{ role: "user", content: "rename foo to bar" }, { role: "assistant", content: "Renamed foo to bar." },
                            { role: "user", content: "and baz?" }, { role: "assistant", content: "Renamed baz too." }]
      end
      registry.refresh_served!("main:served") # the id last listed: q4
      serve_models("q8")
      not_served
      answer("We renamed foo to bar.")

      engine.session.save(state_dir: engine.send(:session_state_dir))
      expect(engine.recap.write_now).to eq("We renamed foo to bar.")
      expect(Samagotchi::RecapStore.read(Samagotchi::Session.session_dir(engine.session.id, state_dir: engine.send(:session_state_dir))))
        .to include(model: "q8", model_configured: "main:served")
      expect(asked).to eq(%w[q4 q8])
    end
  end

  describe Samagotchi::IdleTarget do
    it "doesn't hold a served model fixed, and still resolves it on host_ref's host" do
      named = ->(**settings) { described_class.host_named?(host_registry: registry, model: nil, host_ref: nil, base_url: nil, **settings) }
      expect(named.call(model: "main:served")).to be(false)
      expect(named.call(model: "served", host_ref: "main")).to be(false)
      expect(named.call(model: "main:q4")).to be(true)
      expect(named.call(model: "served", base_url: "http://other.test/v1")).to be(true)

      serve_models("q4")
      registry.refresh_served!("served", host: "main")
      expect(described_class.resolve(model: "served", host_ref: "main", base_url: nil, host_registry: registry).model).to eq("q4")
    end
  end

  describe Samagotchi::Broadcast::TriageModel do
    def resolve(settings) = described_class.resolve(host_registry: registry, get: ->(key) { settings[key] })

    it "lists once in a fresh registry and asks the id, for triage_model and the default.model fallthrough" do
      serve_models("q8")
      expect(resolve({ "broadcast.triage_model" => "main:served" }).target.model).to eq("q8")
      expect(resolve({ "default.model" => "main:served" })).to have_attributes(setting: "default.model", problem: nil)
      expect(resolve({ "default.model" => "main:served" }).target.model).to eq("q8")
      expect(listings).to eq(3)
    end

    it "says why when the host lists several models" do
      serve_models("a", "b")
      expect(resolve({ "recap.model" => "main:served" }).problem).to match(/\Arecap.model: host main lists 2 models/)
    end
  end
end
