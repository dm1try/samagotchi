# frozen_string_literal: true

require "tmpdir"
require "samagotchi/host_registry"
require "samagotchi/system_one"
require_relative "../support/fake_provider_server"

# system_one.model: served — the judge is whatever system_one.host's
# /v1/models lists now: #target makes no request, #ask lists (at most every
# 30 s), and a 422 "not served" (the host swapped models) is asked again once
# with the id a re-list names, inside the ask's deadline.
RSpec.describe Samagotchi::SystemOne::HttpBackend, "with system_one.model: served" do
  around do |example|
    FakeProviderServer.without_webmock do
      Dir.mktmpdir("system-one-served") { |state| with_env("XDG_STATE_HOME" => state) { example.run } }
    end
  end

  let(:server) { FakeProviderServer.start }
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: { "one" => { url: server.base_url, api: :openai, models: %w[declared-q4 declared-q8] } })
  end
  let(:questions) { { "git-push" => Samagotchi::SystemOne::Question.new(id: "git-push", type: :noul, instructions: "allow this push?") } }
  let(:not_served) { { "detail" => [{ "loc" => %w[body model], "msg" => "model q4 is not served by this endpoint" }] } }

  before { described_class.reset_served_seen! }
  after { server.stop }

  def judged(model) = { "model" => model, "answers" => { "git-push" => { "type" => "noul", "noul" => 0.97 } } }

  def serve_models(*ids) = server.default("/v1/models", json: { "object" => "list", "data" => ids.map { |id| { "id" => id } } })

  def backend(model: "served", timeout_ms: 2000) = described_class.new(host_registry: registry, host: "one", model: model, timeout_ms: timeout_ms, env: {})

  def judgments = server.requests.select { |request| request.path == "/v1/systemone" }.map { |request| request.json["model"] }

  def listings = server.requests.count { |request| request.path == "/v1/models" }

  it "sends the id the host lists, not a declared one, and lists at most every 30 s" do
    serve_models("inkling-q8")
    2.times { server.enqueue("/v1/systemone", json: judged("inkling-q8")) }

    expect(backend.ask(state: "x", questions: questions)["git-push"].noul).to eq(0.97)
    backend.ask(state: "x", questions: questions)
    expect(judgments).to eq(%w[inkling-q8 inkling-q8])
    expect(listings).to eq(1)
  end

  it "has #target make no request: the word until something is known, then the listed id" do
    expect(backend.target.last).to eq("served")
    expect(server.requests).to be_empty

    serve_models("inkling-q8")
    registry.refresh_served!("served", host: "one")
    expect(backend.target.last).to eq("inkling-q8")
  end

  it "asks again once with the re-listed id after a 422 not served, and the observer records the one that answered" do
    serve_models("q4")
    registry.refresh_served!("served", host: "one")
    serve_models("q8")
    server.enqueue("/v1/systemone", status: 422, json: not_served)
    server.enqueue("/v1/systemone", json: judged("q8"))
    told = []
    facts = {}
    observer = lambda do |**fact|
      told << fact[:model] if fact.key?(:model)
      facts.merge!(fact)
    end

    expect(backend.ask(state: "x", questions: questions, observer: observer)["git-push"].noul).to eq(0.97)
    expect(judgments).to eq(%w[q4 q8])
    expect(told).to eq(%w[q4 q8])
    expect(facts[:model]).to eq("q8")
  end

  it "logs system_one_model_changed once per change" do
    serve_models("q4")
    server.enqueue("/v1/systemone", json: judged("q4"))
    allow(Samagotchi::Log).to receive(:warn)
    backend.ask(state: "x", questions: questions)
    registry.invalidate_served!("served", host: "one")
    serve_models("q8")
    2.times { server.enqueue("/v1/systemone", json: judged("q8")) }
    backend.ask(state: "x", questions: questions)
    backend.ask(state: "x", questions: questions)

    expect(Samagotchi::Log).to have_received(:warn).with(:guardrails, "system_one_model_changed", hash_including(was: "q4", now: "q8",
                                                                                                                 echo: a_string_ending_with("its own record counts now"))).once
  end

  it "doesn't retry when the re-list names the same id, nor for an explicit model" do
    serve_models("q4")
    server.enqueue("/v1/systemone", status: 422, json: not_served)
    expect { backend.ask(state: "x", questions: questions) }.to raise_error(Samagotchi::SystemOne::BackendError, /422/)
    expect(judgments).to eq(%w[q4])

    server.enqueue("/v1/systemone", status: 422, json: not_served)
    expect { backend(model: "q4").ask(state: "x", questions: questions) }.to raise_error(Samagotchi::SystemOne::BackendError, /422/)
    expect(judgments).to eq(%w[q4 q4])
  end

  it "doesn't retry past the deadline" do
    serve_models("q4")
    registry.refresh_served!("served", host: "one")
    serve_models("q8")
    text = JSON.generate(not_served)
    # A slow 422 (its two halves 0.5 s apart) leaves under 300 ms of 700.
    server.enqueue("/v1/systemone", status: 422, sse: [text[0, 10], text[10..]], delay: 0.5)
    server.enqueue("/v1/systemone", json: judged("q8"))

    expect { backend(timeout_ms: 700).ask(state: "x", questions: questions) }.to raise_error(Samagotchi::SystemOne::BackendError, /422/)
    expect(judgments).to eq(%w[q4])
  end

  it "refuses a host listing several models, with the reason /guardrails shows" do
    serve_models("a", "b", "c")
    expect { backend.ask(state: "x", questions: questions) }
      .to raise_error(Samagotchi::SystemOne::UnsupportedHost, /host one lists 3 models \(a, b, c\); served needs exactly one/)
    expect(judgments).to be_empty

    # Known now, so #target (no request) says it too.
    expect { backend.target }.to raise_error(Samagotchi::SystemOne::UnsupportedHost, /lists 3 models/)
  end
end
