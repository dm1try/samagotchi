# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/toolkit"
require "samagotchi/memory_bundle/system_bundle"
require_relative "support/fake_provider_server"
require_relative "support/effective_model_configs"

# What a turn's record in analytics.json says it ran with: chi_version,
# thinking, llm_context and toolkit (SessionMetrics#note_turn_settings, from
# Engine#generate), through real Engines on both loops against a fake server.
RSpec.describe "a turn record's settings" do
  include_context "effective model configs"

  let(:version) { Samagotchi::VERSION }

  def engine_for(session)
    Samagotchi::Engine.new(host_registry: registry, model_name: session.model_name).tap { |engine| engine.session = session }
  end

  def new_session(model, toolkit: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: project).tap do |session|
      session.toolkit = toolkit
      sessions << session
    end
  end

  def enqueue_reply(path)
    case path
    when "/completion"
      server.enqueue(path, sse: "data: #{JSON.generate(content: "ok", stop: false)}\n\ndata: #{JSON.generate(content: "", stop: true)}\n\n")
    when "/v1/chat/completions" then server.enqueue(path, sse: FakeProviderServer.fixture("text_stream.sse"))
    when "/v1/messages" then server.enqueue(path, sse: FakeProviderServer.fixture("text_stream.hand-written.sse", api: "anthropic"))
    end
  end

  def turn(engine, session, path: "/v1/chat/completions", &on_event)
    enqueue_reply(path)
    engine.run_turn(session, "say ok", on_event: on_event)
  end

  def saved(session)
    records = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir(session.id), "analytics.json")))["turn_records"]
    records.map { |record| record.slice("chi_version", "thinking", "llm_context", "toolkit") }
  end

  def all_four(thinking, llm_context, toolkit = "full")
    { "chi_version" => version, "thinking" => thinking, "llm_context" => llm_context, "toolkit" => toolkit }
  end

  # The llama.cpp hosts as chat hosts, but for "on the native loop".
  before { rewrite_config { |config| EffectiveModelConfigs.chat_hosts!(config) } }

  {
    "the chat loop (openai)" => ["oai:gpt-x", "/v1/chat/completions", "off", "none"],
    "the chat loop, one layer" => ["box:qwen-small", "/v1/chat/completions", "low", "stale"],
    "the chat loop, two layers" => ["splash", "/v1/chat/completions", "off", "stale|forget"],
    "the chat loop (anthropic)" => ["ant:claude-x", "/v1/messages", "medium", "none"]
  }.each do |loop_name, (model, path, thinking, llm_context)|
    it "has all four on #{loop_name}" do
      session = new_session(model)
      turn(engine_for(session), session, path: path)
      expect(saved(session)).to eq([all_four(thinking, llm_context)])
    end
  end

  context "on the native loop" do
    before { rewrite_config }

    { "one layer" => ["box:qwen-small", "low", "stale"], "two layers" => ["splash", "off", "stale|forget"] }.each do |layers, (model, thinking, llm_context)|
      it "has all four, #{layers}" do
        session = new_session(model)
        turn(engine_for(session), session, path: "/completion")
        expect(saved(session)).to eq([all_four(thinking, llm_context)])
      end
    end
  end

  it "differs between two turns with thinking and the toolkit changed between them, also after the worker restarts" do
    session = new_session("box:qwen-small", toolkit: Samagotchi::Toolkit.new(name: "lean"))
    engine = engine_for(session)
    turn(engine, session)
    engine.thinking_override = :high
    session.toolkit = session.toolkit.adding("delegate").removing("web_fetch")
    turn(engine, session)
    two = [all_four("low", "stale", "lean"), all_four("high", "stale", "lean +delegate -web_fetch")]
    expect(saved(session)).to eq(two)

    session.save
    woken = Samagotchi::Session.load(session.id)
    turn(engine_for(woken), woken)
    expect(saved(woken)).to eq(two + [two.last])
  end

  it "keeps the toolkit the turn declares when /toolkit changes the session's while it runs" do
    session = new_session("box:qwen-small", toolkit: Samagotchi::Toolkit.new(name: "lean"))
    engine = engine_for(session)
    engine.register_hook(:before_turn) { |_event| session.toolkit = session.toolkit.adding("delegate") }
    turn(engine, session)
    expect(saved(session).last["toolkit"]).to eq("lean")
  end

  it "says full for a kit that doesn't resolve (what the turn runs as), with the session's own changes" do
    session = new_session("box:qwen-small", toolkit: Samagotchi::Toolkit.new(name: "gone"))
    engine = engine_for(session)
    turn(engine, session)
    session.toolkit = session.toolkit.removing("web_fetch")
    turn(engine, session)
    expect(saved(session).map { |record| record["toolkit"] }).to eq(["full", "full -web_fetch"])
  end

  it "leaves llm_context out when the strategy can't be resolved" do
    session = new_session("box:qwen-small")
    engine = engine_for(session)
    allow(Samagotchi::LLMContextStrategy).to receive(:explain).and_raise(RuntimeError, "broken")
    turn(engine, session)
    expect(saved(session)).to eq([all_four("low", nil).compact])
  end

  it "has all four in a running turn's checkpoint" do
    session = new_session("box:qwen-small")
    engine = engine_for(session)
    checkpoint = nil
    turn(engine, session) do |event|
      next unless event[:type] == :generation_started

      engine.checkpoint_metrics
      checkpoint = saved(session)
    end
    expect(checkpoint).to eq([all_four("low", "stale")])
  end

  it "has only chi_version for a turn that failed before its settings were set" do
    session = new_session("box:qwen-small")
    engine = engine_for(session)
    allow(engine).to receive(:refresh_profile!).and_raise(RuntimeError, "no profile")
    expect { engine.run_turn(session, "say ok") }.to raise_error(RuntimeError, "no profile")
    expect(saved(session)).to eq([{ "chi_version" => version }])
  end
end
