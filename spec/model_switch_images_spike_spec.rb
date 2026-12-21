# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require_relative "support/fake_provider_server"

RSpec.describe "Provider vision refusal in conversation history" do
  let(:server) { FakeProviderServer.start }
  let(:dir) { Dir.mktmpdir("image-refusal") }
  let(:shot) { File.expand_path("fixtures/images/tiny.png", __dir__) }

  around do |example|
    FakeProviderServer.without_webmock { example.run }
  end

  after do
    server.stop
    FileUtils.rm_rf(dir)
  end

  def build_engine(model: "box:text-only", host: "box", host_config: {}, listed: %w[text-only other])
    server.default("/v1/models", json: { object: "list", data: listed.map { |id| { id: id } } })
    registry = Samagotchi::HostRegistry.new(hosts_config: {
      host => { url: server.base_url, api: :openai, remote: true }.merge(host_config)
    })
    session = Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: dir)
    ref = Samagotchi::ImageStore.ingest(File.join(dir, session.id), path: shot,
                                        resizer: Samagotchi::ImageResizer.new(nil))
    session.messages = [{ role: "user", content: "look", images: [ref] }, { role: "model", content: "ok" }]
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: model)
    engine.session_state_dir = dir
    [engine, session, ref]
  end

  def capture
    yield
    nil
  rescue StandardError => e
    e
  end

  def chat_requests
    server.requests.select { |request| request.path == "/v1/chat/completions" }
  end

  def refusal_response
    server.enqueue("/v1/chat/completions", status: 500,
                                           json: FakeProviderServer.fixture("llamacpp_error_500_no_mmproj.hand-written.json"))
  end

  def success_response
    server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))
  end

  def expect_refusal_then_text(host_config: {})
    engine, session, = build_engine(host_config: host_config)
    refusal_response
    success_response

    error = capture { engine.run_turn(session, "next") }
    expect(error).to be_a(Samagotchi::LLM::VisionUnsupported)
    expect(error).to be_provider_refused
    expect(error.summary).to include("earlier images go as text lines from your next message")

    expect { engine.run_turn(session, "again") }.not_to raise_error
    requests = chat_requests
    expect(requests.size).to eq(2)
    expect(requests.first.json["messages"].to_s).to include("image_url", "data:image/png;base64,")
    expect(requests.last.json["messages"].to_s).not_to include("image_url")
    expect(requests.last.json["messages"].to_s).to include("not sent: this model can't see images")
  end

  it "remembers a provider refusal and sends earlier images as text lines next turn" do
    expect_refusal_then_text
  end

  it "lets the provider refusal win over config vision: true" do
    expect_refusal_then_text(host_config: { vision: true })
  end

  it "refuses a new image up front after the note, without sending a request" do
    engine, session, = build_engine
    refusal_response
    error = capture { engine.run_turn(session, "next") }
    expect(error).to be_a(Samagotchi::LLM::VisionUnsupported)

    before = chat_requests.size
    new_image_error = capture { engine.run_turn(session, "new", images: [{ path: shot }]) }

    expect(new_image_error).to be_a(Samagotchi::LLM::VisionUnsupported)
    expect(new_image_error).not_to be_provider_refused
    expect(new_image_error.message).to include("the provider refused images (")
    expect(new_image_error.summary).not_to include("earlier images go as text lines")
    expect(chat_requests.size).to eq(before)
  end

  it "does not apply the note to another model ref" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(
      Samagotchi::VisionSupport::Answer.new(value: nil, reason: nil)
    )
    engine, session, = build_engine
    refusal_response
    error = capture { engine.run_turn(session, "next") }
    expect(error).to be_provider_refused

    engine.switch_model!("box:other")
    engine.store_model!(session)

    expect(engine.send(:turn_vision, session).capability.value).to be_nil
  end

  it "starts fresh when a served alias changes its served id" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(
      Samagotchi::VisionSupport::Answer.new(value: nil, reason: nil)
    )
    engine, session, = build_engine(model: "main:served", host: "main", listed: %w[text-only])
    refusal_response
    error = capture { engine.run_turn(session, "next") }
    expect(error).to be_provider_refused

    server.default("/v1/models", json: { object: "list", data: [{ id: "other" }] })
    success_response
    expect { engine.run_turn(session, "again") }.not_to raise_error

    requests = chat_requests
    expect(requests.size).to eq(2)
    expect(requests.last.json["model"]).to eq("other")
    expect(requests.last.json["messages"].to_s).to include("image_url")
  end

  it "does not remember a non-vision provider failure" do
    engine, session, = build_engine
    server.enqueue("/v1/chat/completions", status: 400, json: { error: { message: "bad request" } })
    success_response

    error = capture { engine.run_turn(session, "next") }
    expect(error).to be_a(Samagotchi::LLM::BadRequest)
    expect(error).not_to be_a(Samagotchi::LLM::VisionUnsupported)
    expect { engine.run_turn(session, "again") }.not_to raise_error

    expect(chat_requests.last.json["messages"].to_s).to include("image_url")
  end
end
