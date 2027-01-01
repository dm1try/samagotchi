# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "support/test_backend"

RSpec.describe Samagotchi::Engine, "#run_turn with images" do
  around do |example|
    original = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Ornith"
    Dir.mktmpdir("chi-state") do |dir|
      @state_dir = dir
      example.run
    end
  ensure
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
  end

  let(:client) { test_client }
  let(:backend) { test_backend }
  let(:engine) do
    test_engine(backend, client: client, profile: "qwen36").tap do |e|
      e.session_state_dir = @state_dir
    end
  end
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Ornith", working_directory: Dir.pwd) }
  let(:shot) { File.expand_path("fixtures/images/tiny.png", __dir__) }
  let(:events) { [] }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    session.messages = [{ role: "system", content: "sys" }, { role: "user", content: "earlier" }, { role: "model", content: "ok" }]
  end

  def result_for(messages)
    Samagotchi::LLM::ModelResult.new(text: "a red square", conversation: messages + [{ role: "model", content: "a red square" }],
                                     exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
  end

  def turn(prompt = "what's this?", **options)
    engine.run_turn(session, prompt, on_event: ->(e) { events << e }, **options)
  end

  def answer(value, reason = nil) = Samagotchi::VisionSupport::Answer.new(value: value, reason: reason)

  it "stores a {path:} image, announces its ref and sends it on the user message" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(answer(true))
    sent = nil
    turn_context = nil
    allow(backend).to receive(:complete) do |messages:, context: nil, **|
      sent = messages
      turn_context = context
      result_for(messages)
    end

    turn(images: [{ path: shot }])

    started = events.find { |e| e[:type] == :turn_started }
    ref = started[:images].first
    expect(ref).to include(name: "tiny.png", width: 3, height: 2, mime: "image/png", source: "user")
    expect(File.binread(File.join(@state_dir, session.id, ref[:file]))).to eq(File.binread(shot))
    expect(sent.last.except(:turn_id)).to eq({ role: "user", content: "what's this?", images: [ref], at: message_at })
    expect(session.messages[-2]).to include(images: [ref])
    expect(turn_context).to have_attributes(image_count: 1)
    expect(Samagotchi::MessageTime.iso(turn_context.wall)).to eq(started[:at])
    expect(turn_context.settings.vision.session_dir).to eq(File.join(@state_dir, session.id))
  end

  it "accepts a {file:} ref already in the session, rebuilt from the file" do
    stored = Samagotchi::ImageStore.ingest(File.join(@state_dir, session.id), path: shot, resizer: Samagotchi::ImageResizer.new(nil))
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(answer(true))
    sent = nil
    allow(backend).to receive(:complete) { |messages:, **| sent = messages; result_for(messages) }

    turn(images: [{ "file" => stored[:file], "name" => "paste.png", "width" => 9999 }])

    expect(sent.last[:images]).to eq([stored.merge(name: "paste.png")])
  end

  it "refuses before anything is kept when the model can't see images" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(answer(false, "the server has no vision model loaded"))
    expect(backend).not_to receive(:complete)
    expect(engine.send(:reminder_queue)).not_to receive(:inject!)
    before = session.messages.map(&:dup)

    expect { turn(images: [{ path: shot }]) }.to raise_error(Samagotchi::LLM::VisionUnsupported)

    expect(events.map { |e| e[:type] }).to eq(%i[turn_started turn_failed])
    failed = events.last
    expect(failed).to include(error_kind: :vision_unsupported, retryable: false)
    expect(failed[:summary]).to include("can't take images: the server has no vision model loaded", "send text only")
    expect(failed[:summary]).not_to include("earlier images go as text lines")
    expect(session.messages).to eq(before)
    expect(Samagotchi::Session.load(session.id, state_dir: @state_dir).messages).to eq(before)
  end

  it "fails the turn for a ref outside the session's images (traversal)" do
    expect(backend).not_to receive(:complete)
    expect { turn(images: [{ file: "../../etc/passwd" }]) }.to raise_error(Samagotchi::ImageStore::Error, /unknown image/)
    expect(events.map { |e| e[:type] }).to eq(%i[turn_started turn_failed])
    expect(events.first).not_to have_key(:images)
  end

  it "fails the turn for a path that isn't an image" do
    text = File.join(@state_dir, "notes.png")
    File.write(text, "plain text")
    expect { turn(images: [{ path: text }]) }.to raise_error(Samagotchi::ImageStore::Error, /notes\.png is not an image/)
  end

  it "remembers a provider refusal after a tool step with kept steps" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(answer(nil))
    ref = Samagotchi::ImageStore.ingest(File.join(@state_dir, session.id), path: shot,
                                        resizer: Samagotchi::ImageResizer.new(nil))
    partial = session.messages + [{ role: "tool_response", content: "[shots] ok", tool_call_id: "c1", images: [ref] }]
    error = Samagotchi::LLM::VisionUnsupported.new("Ornith: HTTP 500: image input is not supported",
                                                   host: "Ornith", status: 500, provider_refused: true)
    allow(backend).to receive(:complete) do
      Samagotchi::LLM::FailedTurn.attach(error, partial)
      error.kept_steps = 1
      raise error
    end

    expect { turn }.to raise_error(Samagotchi::LLM::VisionUnsupported) do |raised|
      expect(raised).to be_a(Samagotchi::LLM::FailedTurn)
    end
    expect(error.kept_steps).to eq(1)
    expect(engine.send(:turn_vision, session).capability)
      .to have_attributes(value: false, reason: %r{provider refused images \(\d\d:\d\d; /model Ornith tries again\)})
  end

  it "does not remember a non-vision provider failure" do
    allow(Samagotchi::VisionSupport).to receive(:for).and_return(answer(nil))
    error = Samagotchi::LLM::ServerError.new("Ornith: HTTP 500: boom", host: "Ornith", status: 500)
    allow(backend).to receive(:complete) { raise error }

    expect { turn }.to raise_error(Samagotchi::LLM::ServerError)
    expect(engine.send(:turn_vision, session).capability.value).to be_nil
  end

  it "doesn't ask whether the model sees images on a turn without any" do
    expect(Samagotchi::VisionSupport).not_to receive(:for)
    allow(backend).to receive(:complete) { |messages:, **| result_for(messages) }

    turn

    expect(events.first).not_to have_key(:images)
    expect(session.messages[-2].except(:turn_id)).to eq({ role: "user", content: "what's this?", at: message_at })
  end
end
