# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/bridge"
require "samagotchi/engine"
require "samagotchi/session"
require "support/bridge_parts"
require "support/fake_chat_adapter"
require "support/task_dirs"
require "support/test_backend"

# Running now reads the conversation's own tasks, and a page reads the list
# again when a turn's end event arrives: a task the turn started must be the
# conversation's at that event, not a moment later (between the running turn's
# rows, which the event clears, and the saved messages there is no gap).
RSpec.describe Samagotchi::Bridge, "#own_task_ids at a turn's end" do
  include BridgeParts
  include TaskDirs

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { with_task_dir { example.run } } }

  let(:client) { test_client }
  let(:adapter) { FakeChatAdapter.new }
  let(:engine) { chat_engine(adapter, client: client) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd) }
  let(:bridge) do
    described_class.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: session.id)
  end

  # [event type, own_task_ids read at that event]
  let(:reads) { [] }

  def watch
    lambda do |event|
      next unless %i[tool_call_completed turn_completed turn_canceled].include?(event[:type])

      reads << [event[:type], bridge.send(:own_task_ids)]
    end
  end

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(session).to receive(:save)
    # Before and after the Bridge's own observers, so no order hides a gap.
    engine.event_log.subscribe(observer: watch)
    bridge.start
    engine.event_log.subscribe(observer: watch)
  end

  after { bridge.stop }

  def created = Samagotchi::Tools::TaskRuntime.list_records.map(&:id)

  def expect_own_at(type)
    expect(created.size).to eq(1)
    expect(reads.filter_map { |at, ids| ids if at == type }).to eq([created, created])
  end

  it "holds a task the turn started when turn_completed goes out (the chat loop)" do
    adapter.enqueue(FakeChatAdapter.tools(["c1", "task_create", { "command" => "sleep 30" }]), FakeChatAdapter.text("started"))

    engine.run_turn(session, "build it")

    expect_own_at(:turn_completed)
  end

  context "with an Engine on the native loop" do
    let(:engine) { Samagotchi::Engine.new(client: client, profile: "gemma4") }

    it "holds it on the native loop too" do
      allow(client).to receive(:complete).and_return(%(<|tool_call>call:task_create{command: "sleep 30"}<tool_call|>), "started")

      engine.run_turn(session, "build it")

      expect_own_at(:turn_completed)
    end
  end

  it "holds it when the turn is stopped after the call" do
    engine.event_log.subscribe(observer: ->(event) { engine.turn_state.cancel!(:user) if event[:type] == :tool_call_completed })
    adapter.enqueue(FakeChatAdapter.tools(["c1", "task_create", { "command" => "sleep 30" }]), FakeChatAdapter.text("never"))

    engine.run_turn(session, "build it")

    expect_own_at(:turn_canceled)
  end
end
