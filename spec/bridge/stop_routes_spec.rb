# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge"

# What each stop route answers for each outcome its source can give
# (RunningNow::StopResult). The stops themselves: spec/running_now/, and
# spec/bridge_spec.rb with real tasks and a real TurnState.
RSpec.describe Samagotchi::Bridge::StopRoutes do
  let(:host) do
    Class.new do
      include Samagotchi::Bridge::HttpIO
      include Samagotchi::Bridge::StopRoutes

      def initialize(sources) = sources.each { |name, source| instance_variable_set(name, source) }
      def fetched(hash, key) = hash[key] || hash[key.to_sym]
    end
  end

  def result(outcome, **fields) = Samagotchi::RunningNow::StopResult.new(outcome: outcome, **fields)

  def answer(handler, ivar, result, body)
    source = double(stop: result)
    host.new(ivar => source, :@session_id => "s1").send(handler, "s1", JSON.generate(body)).drop(1)
  end

  it "answers a task's stop: 200, two 409s, 404 and 500, each as its result says" do
    record = Struct.new(:status, :stop_reason).new("stopped", "stopped_by_user")
    ended = Struct.new(:status).new("failed")
    stop = lambda do |result|
      source = instance_double(Samagotchi::RunningNow::Tasks, stop: result)
      host.new(:@running_tasks => source).send(:handle_task_stop, "s1", '{"task_id":"t"}').drop(1)
    end

    expect(stop.call(result(:stopped, record: record))).to eq([200, { status: "stopped", stop_reason: "stopped_by_user", task_id: "t" }])
    expect(stop.call(result(:not_running, record: ended))).to eq([409, { error: "not_running", status: "failed", task_id: "t" }])
    running = Struct.new(:status).new("running")
    expect(stop.call(result(:not_verified, record: running))).to eq([409, { error: "not_verified", status: "running", task_id: "t" }])
    expect(stop.call(result(:not_verified))).to eq([409, { error: "not_verified", task_id: "t" }])
    expect(stop.call(result(:not_found))).to eq([404, { error: "task_not_found", task_id: "t" }])
    expect(stop.call(result(:failed, error: "Error: no"))).to eq([500, { error: "bridge_error", detail: "Error: no" }])
  end

  it "answers a command's stop: 202, 409, 400, and 501 before it reads the body" do
    stop = lambda do |outcome, body, stoppable: true|
      source = instance_double(Samagotchi::RunningNow::Shell, stoppable?: stoppable, stop: result(outcome))
      host.new(:@running_shell => source).send(:handle_command_stop, "s1", body).drop(1)
    end

    expect(stop.call(:requested, '{"command_id":"c1"}')).to eq([202, { status: "stop_requested", command_id: "c1" }])
    expect(stop.call(:not_running, '{"command_id":"c1"}')).to eq([409, { error: "not_running", command_id: "c1" }])
    expect(stop.call(:requested, "{}")).to eq([400, { error: "missing_fields", detail: "command_id required" }])
    expect(stop.call(:unavailable, "{}", stoppable: false)).to eq([501, { error: "commands_unavailable" }])
  end

  it "answers a cancel: 202 with its reason, and 409 in three words" do
    stop = lambda do |outcome|
      source = instance_double(Samagotchi::RunningNow::Turn, stop: result(outcome))
      host.new(:@running_turn => source, :@session_id => "s1").send(:handle_cancel, "s1", '{"reason":"user"}').drop(1)
    end

    expect(stop.call(:requested)).to eq([202, { status: "cancel_requested", session_id: "s1", reason: "user" }])
    expect(stop.call(:turn_mismatch))
      .to eq([409, { error: "turn_mismatch", detail: "the running turn is not the one named", session_id: "s1" }])
    expect(stop.call(:cancel_failed)).to eq([409, { error: "cancel_failed", detail: "could not cancel", session_id: "s1" }])
    expect(stop.call(:not_running)).to eq([409, { error: "not_running", detail: "no active turn to cancel", session_id: "s1" }])
  end
end
