# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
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

  describe "/model after a refusal: images are tried again" do
    def refused_engine(**)
      engine, session, = build_engine(**)
      engine.session = session
      refusal_response
      expect(capture { engine.run_turn(session, "next") }).to be_provider_refused
      [engine, session]
    end

    def model(engine, line, confirm: true)
      Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                      default_model: nil, save: ->(_) {}).run("/model #{line}", confirm: confirm)
    end

    def text_turn(engine, session)
      success_response
      engine.run_turn(session, "again")
      chat_requests.last.json["messages"].to_s
    end

    def refused?(engine, name = engine.effective_model_name)
      !engine.image_refusal(engine.effective_model(Samagotchi::ModelChoice.new(name: name, typed: name))).nil?
    end

    it "sends them with the next message, and remembers a second refusal" do
      engine, session = refused_engine
      expect(text_turn(engine, session)).not_to include("image_url")

      expect(model(engine, "box:text-only --yes").status).to eq(:ok)
      refusal_response
      error = capture { engine.run_turn(session, "with images") }

      expect(chat_requests.last.json["messages"].to_s).to include("image_url")
      expect(error).to be_provider_refused
      expect(text_turn(engine, session)).not_to include("image_url")
    end

    it "keeps them once the host takes them" do
      engine, session = refused_engine
      model(engine, "box:text-only --yes")

      expect(text_turn(engine, session)).to include("image_url")
      expect(text_turn(engine, session)).to include("image_url")
    end

    it "forgets nothing for a /model that only asks, or that fails" do
      engine, = refused_engine

      expect(model(engine, "box:other").confirm).not_to be_nil
      expect(model(engine, "nohost:org/text-only --yes").status).to eq(:error)
      expect(refused?(engine)).to be(true)
    end

    it "forgets only the refusal of the model it goes to" do
      engine, session = refused_engine
      model(engine, "box:other --yes")
      expect(refused?(engine, "box:text-only")).to be(true)

      model(engine, "box:text-only --yes")
      expect(refused?(engine)).to be(false)
      expect(text_turn(engine, session)).to include("image_url")
    end

    it "finds the refusal behind an alias" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("pic" => "box:text-only")
      engine, session = refused_engine

      model(engine, "pic --yes")

      expect(text_turn(engine, session)).to include("image_url")
    end

    it "finds the refusal of the id a served model runs on" do
      engine, session = refused_engine(model: "main:served", host: "main", listed: %w[text-only])
      expect(text_turn(engine, session)).not_to include("image_url")

      model(engine, "main:served --yes")

      expect(text_turn(engine, session)).to include("image_url")
    end

    it "keeps the refusal through a switch no /model made (a before_turn hook's)" do
      engine, session = refused_engine

      engine.switch_model!("box:other")
      engine.switch_model!("box:text-only")

      expect(text_turn(engine, session)).not_to include("image_url")
    end

    it "refuses a new image naming the way out, and takes it after that /model" do
      engine, session = refused_engine

      error = capture { engine.run_turn(session, "new", images: [{ path: shot }]) }
      expect(error.message).to match(%r{the provider refused images \(\d\d:\d\d; /model box:text-only tries again\)})

      model(engine, "box:text-only --yes")
      success_response
      expect { engine.run_turn(session, "new", images: [{ path: shot }]) }.not_to raise_error
      expect(chat_requests.last.json["messages"].to_s.scan("data:image/png;base64,").size).to eq(2)
    end

    it "does the same on a native host" do
      allow(Samagotchi::VisionSupport).to receive(:for)
        .and_return(Samagotchi::VisionSupport::Answer.new(value: true, reason: nil))
      allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
      registry = Samagotchi::HostRegistry.new(hosts_config: { "native" => { host: "native.test", port: 8080 } })
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "native:pic", working_directory: dir)
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "native:pic")
      engine.session = session
      engine.instance_variable_get(:@vision_refusals).remember("native:pic")
      expect(engine.turn_vision(session)).not_to be_sendable

      model(engine, "native:pic --yes")

      expect(engine.turn_vision(session)).to be_sendable
    end
  end
end
