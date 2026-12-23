# frozen_string_literal: true

require "spec_helper"
require "samagotchi/cancellation_controller"
require "samagotchi/running_now/turn"
require "samagotchi/bridge/turn_accumulator"
require "samagotchi/tool_activity"
require "samagotchi/tool_row_fields"
require "samagotchi/turn_state"

RSpec.describe Samagotchi::RunningNow::Turn do
  let(:state) { Samagotchi::TurnState.new(clock: -> { 0.0 }) }
  let(:accumulator) { Samagotchi::Bridge::TurnAccumulator.new }
  let(:source) do
    described_class.new(current: -> { accumulator.current_turn }, running: -> { state.running? }, controller: -> { state.controller },
                        cancel: ->(reason, turn_id) { state.cancel!(reason, turn_id: turn_id) },
                        now: -> { Time.iso8601("2026-12-23T10:03:12Z") })
  end

  def begin_turn(id: "t1", **event)
    controller = Samagotchi::CancellationController.new
    context = id && Struct.new(:id, :settings).new(id, {})
    state.begin!(controller: controller, sink: nil, context: context)
    accumulator.call({ type: :turn_started, prompt: "Run the tests\nand fix them", origin: { client_id: "web:1" }, turn_id: id,
                       at: "2026-12-23T10:00:00.000Z" }.merge(event))
    controller
  end

  # A tool call's start as ToolRunner announces it.
  def tool(name, index: 0, **call)
    accumulator.call(type: :tool_call_started, iteration: 2, call_index: index, tool: name,
                     params: Samagotchi::ToolActivity.tool_activity_params(name, call))
  end

  describe "#jobs" do
    it "is empty between turns" do
      expect(source.jobs).to eq([])
    end

    it "gives the turn: its first words, who sent it, its time, its stop" do
      begin_turn

      expect(source.jobs).to contain_exactly(
        have_attributes(id: "turn:t1", backend: :thread, actor: "client", label: "Turn: Run the tests and fix them", state: :running,
                        elapsed_ms: 192_000, parent: nil, blocks: :message, waits_for: nil, stop: true, pid: nil, step: nil, tool: nil)
      )
    end

    it "names what woke it, or the author who isn't the owner, and is just Turn with no prompt" do
      begin_turn(origin: { client_id: "system:reminder" }, prompt: nil)
      expect(source.jobs.first).to have_attributes(actor: "reminder", label: "Turn")

      accumulator.call(type: :turn_started, prompt: "x", origin: { client_id: "participant:g1", author: "p:g1" }, turn_id: "t2")
      expect(source.jobs.first.actor).to eq("p:g1")
    end

    it "gives a turn with no id no stop: it can't be named" do
      begin_turn(id: nil)

      expect(source.jobs.first).to have_attributes(id: "turn:", stop: false)
    end

    it "lists the tool calls that run now as its parts, not the finished ones" do
      begin_turn
      tool("read", index: 0, content: "a.rb")
      accumulator.call(type: :tool_call_completed, iteration: 2, call_index: 0, tool: "read", output: "x")
      tool("execute", index: 1, content: "ruby bench/import.rb")

      expect(source.jobs.drop(1)).to contain_exactly(
        have_attributes(id: "step:t1:2.1", parent: "turn:t1", backend: :process, actor: "model", blocks: :turn, stop: false,
                        label: 'command="ruby bench/import.rb"', tool: "execute", waits_for: nil, elapsed_ms: be_an(Integer))
      )
      expect(source.jobs.first.step).to eq(2)
    end

    it "calls an execute by its command, also when the model described it: one line, redacted before the cut" do
      begin_turn
      secret = "ghp_#{"a1B2" * 9}"
      ["cd app &&\n  make all", "echo #{"x" * 180} #{secret}"].each_with_index do |command, index|
        call = { content: command, description: "Build it" }
        accumulator.call(type: :tool_call_started, iteration: 1, call_index: index, tool: "execute",
                         params: Samagotchi::ToolActivity.tool_activity_params("execute", call),
                         **Samagotchi::ToolRowFields.for("execute", call, cwd: "/p"))
      end

      first, second = source.jobs.drop(1).map(&:label)
      expect(first).to eq("cd app && make all")
      expect(second).to start_with("echo xxx").and(satisfy { |label| !label.include?("ghp_") && label.length <= 200 })
    end

    it "calls another step by its title, else its params, else its tool" do
      begin_turn
      accumulator.call(type: :tool_call_started, iteration: 1, call_index: 0, tool: "read", params: 'path="/p/lib/a.rb"', title: "lib/a.rb")
      accumulator.call(type: :tool_call_started, iteration: 1, call_index: 1, tool: "task_list", params: nil)

      expect(source.jobs.drop(1).map(&:label)).to eq(["lib/a.rb", "task_list"])
    end

    {
      ["task_wait", { content: "20261223100000-3f9a2c1d", timeout: "60" }] => "task:20261223100000-3f9a2c1d",
      ["delegate_result", { session: "9d0e1f2a" }] => "session:9d0e1f2a",
      ["delegate", { session: "9d0e1f2a", content: "go on" }] => "session:9d0e1f2a",
      ["delegate", { content: 'write session="abc"' }] => "delegate",
      ["ask_session", { session: "9d0e1f2a", content: "how?" }] => "session:9d0e1f2a",
      ["ask_session", { token: "tok" }] => "session"
    }.each do |(name, call), waits_for|
      it "says a #{name} (#{call.keys.join(", ")}) waits for #{waits_for}, on its line and the turn's" do
        begin_turn
        tool(name, **call)

        expect(source.jobs.map(&:waits_for)).to eq([waits_for, waits_for])
      end
    end

    it "says the turn waits for the user's answer, or for the parent session's once the question was passed up" do
      begin_turn
      accumulator.call(type: :question_requested, pending_question: { id: "q1", question: "ok?" })
      expect(source.jobs.first.waits_for).to eq("answer")

      accumulator.call(type: :question_relay, id: "q1", relayed_to: { parent_id: "par1", parent_short: "par1", relay_id: "r" })
      expect(source.jobs.first.waits_for).to eq("relay:par1")

      accumulator.call(type: :question_answered, id: "q1")
      expect(source.jobs.first.waits_for).to be_nil
    end
  end

  describe "#stop" do
    it "cancels the turn it names with the caller's reason, and the turn then says stopping" do
      controller = begin_turn

      expect(source.stop("t0", reason: :user).outcome).to eq(:turn_mismatch)
      expect(controller).not_to be_cancelled
      expect(source.stop("t1", reason: :user).outcome).to eq(:requested)
      expect(controller.reason).to eq(:user)
      expect(source.jobs.first.state).to eq(:stopping)
      expect(source.stop("t1", reason: :user).outcome).to eq(:cancel_failed)
    end

    it "cancels whichever runs without an id, and has nothing to stop between turns" do
      expect(source.stop.outcome).to eq(:not_running)
      controller = begin_turn

      expect(source.stop(reason: :ctrl_c).outcome).to eq(:requested)
      expect(controller.reason).to eq(:ctrl_c)
    end
  end
end
