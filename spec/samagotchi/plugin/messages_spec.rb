# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/kernel_loop"
require "samagotchi/session"
require "samagotchi/bridge"
require "support/bridge_parts"
require "samagotchi/owner_prompt"
require "samagotchi/plugin/context"
require "support/thinking_off"
require "support/test_kernel"

# ctx.messages (plan O1): no system prompt; mid-turn a worker's holds the
# turn so far (from its Bridge), a one-shot's is the conversation before it.
RSpec.describe "ctx.messages" do
  include BridgeParts

  include_context "thinking off"

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:client) { test_client }
  let(:kernel) { test_kernel(client: client) }
  let(:engine) { Samagotchi::Engine.new(client: client, kernel: kernel) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd) }
  let(:ctx) do
    Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: engine.send(:plugin_host))
  end
  let(:seen_mid_turn) { [] }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(kernel).to receive(:run) do |messages, **options|
      options[:on_stream_event].call({ type: :generation_chunk, iteration: 1, content: "Half an ans" })
      seen_mid_turn << [ctx.messages.map { |m| [m[:role], m[:content]] }, ctx.messages_partial?]
      Samagotchi::LLM::ModelResult.new(text: "ok", conversation: [*messages, { role: "model", content: "ok" }],
                                       exhausted: false, pending_tool_calls: false, tool_activity: [])
    end
  end

  it "leaves out the system prompt an Engine's conversation starts with" do
    session.messages = [{ role: "system", content: "the prompt" }, { role: "user", content: "hi" },
                        { role: "system", content: "a note", kind: "context_note" }]
    engine.session = session

    expect(ctx.messages.map { |m| m[:content] }).to eq(["hi", "a note"])
    expect(ctx.messages_partial?).to be(false)
  end

  it "is the conversation before a running turn without a Bridge (a one-shot), and says so" do
    session.messages = [{ role: "system", content: "the prompt" }, { role: "user", content: "earlier" }]
    engine.session = session
    engine.run_turn(session, "now", on_event: ->(_e) {})

    expect(seen_mid_turn).to eq([[[%w[user earlier]], true]])
  end

  it "adds the running turn so far with a Bridge (a worker)" do
    engine.session = session
    bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: session.id)
    bridge.start
    begin
      engine.run_turn(session, "now", on_event: ->(_e) {})
    ensure
      bridge.stop
    end

    expect(seen_mid_turn).to eq([[[["user", "now"], ["model", "Half an ans"]], false]])
    # Between turns: the saved conversation, the turn once.
    expect(ctx.messages.map { |m| [m[:role], m[:content]] }).to eq([%w[user now], %w[model ok]])
  end

  describe "through:" do
    let(:gone) { "that answer is no longer in this conversation" }

    before do
      session.messages = [
        { role: "user", content: "q1", turn_id: "t1" }, { role: "model", content: "", tool_calls: [] },
        { role: "tool", content: "out" }, { role: "model", content: "a1" },
        { role: "user", content: "q2", turn_id: "t2" }, { role: "model", content: "a2" },
        { role: "user", content: "stopped", turn_id: "t3" }
      ]
      engine.session = session
    end

    def through(turn_id) = ctx.messages(through: turn_id).map { |m| m[:content] }

    it "ends with that turn's answer, the newest one's too" do
      expect(through("t1")).to eq(["q1", "", "out", "a1"])
      expect(through("t2").last).to eq("a2")
      expect(ctx.messages(through: "t1")).to be_frozen
      expect(ctx.messages.size).to eq(7)
    end

    it "raises for an id of no turn here, an empty one and a turn with no answer, never the newest answer instead" do
      ["nope", "", "t3"].each do |id|
        expect { through(id) }.to raise_error(Samagotchi::Plugin::CommandError, gone), id.inspect
      end
    end

    it "raises for an answer the user hid from the model, not for another turn's" do
      # As Engine#plugin_messages gives it (LLMContextView.side's mark).
      list = session.messages.map { |m| m[:content] == "a1" ? m.merge(Samagotchi::LLMContextView::HIDDEN => true) : m }
      ctx = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {},
                                            host: instance_double(Samagotchi::Plugin::Host, messages: -> { list }))

      expect { ctx.messages(through: "t1") }.to raise_error(Samagotchi::Plugin::CommandError, "that answer is hidden from the model")
      expect(ctx.messages(through: "t2").last[:content]).to eq("a2")
    end

    it "is a running turn as far as it got" do
      session.messages = []
      allow(kernel).to receive(:run) do |messages, **options|
        options[:on_stream_event].call({ type: :generation_chunk, iteration: 1, content: "Half an ans" })
        id = ctx.messages.last(2).first[:turn_id]
        seen_mid_turn << ctx.messages(through: id).map { |m| m[:content] }
        Samagotchi::LLM::ModelResult.new(text: "ok", conversation: [*messages, { role: "model", content: "ok" }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      end
      bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: session.id)
      bridge.start
      begin
        engine.run_turn(session, "now", on_event: ->(_e) {}, id: "t9")
      ensure
        bridge.stop
      end
      expect(seen_mid_turn).to eq([["now", "Half an ans"]])
    end
  end

  describe "Bridge::TurnAccumulator.messages_of" do
    it "turns the prompt, text and merged lines into messages, in order, without tools" do
      turn = { prompt: "do it", images: [{ file: "images/a.png" }], parts: [
        { kind: "thinking", iteration: 1, text: "hm" },
        { kind: "text", iteration: 1, text: "Looking " },
        { kind: "tool", iteration: 1, tool: "read" },
        { kind: "text", iteration: 2, text: "now." },
        { kind: "input", iteration: 2, text: "also this" },
        { kind: "text", iteration: 3, text: "Sure." }
      ] }

      expect(Samagotchi::Bridge::TurnAccumulator.messages_of(turn)).to eq([
        { role: "user", content: "do it", images: [{ file: "images/a.png" }] },
        { role: "model", content: "Looking now." },
        { role: "user", content: "also this" },
        { role: "model", content: "Sure." }
      ])
    end

    it "gives the prompt the turn's id, as the saved one has (an owner prompt to OwnerPrompt)" do
      messages = Samagotchi::Bridge::TurnAccumulator.messages_of({ prompt: "go", turn_id: "t1", parts: [] })

      expect(messages).to eq([{ role: "user", content: "go", turn_id: "t1" }])
      expect(Samagotchi::OwnerPrompt.message?(messages.first)).to be(true)
    end

    it "has no prompt message for a continue turn" do
      expect(Samagotchi::Bridge::TurnAccumulator.messages_of({ prompt: nil, parts: [] })).to eq([])
    end
  end
end
