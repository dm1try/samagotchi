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

  it "answers a task's stop: 200, 409, 404 and 500, each as its result says" do
    record = Struct.new(:status, :stop_reason).new("stopped", "stopped_by_user")
    ended = Struct.new(:status).new("failed")
    stop = ->(result) { answer(:handle_task_stop, :@running_tasks, result, { task_id: "t" }) }

    expect(stop.call(result(:stopped, record: record))).to eq([200, { status: "stopped", stop_reason: "stopped_by_user", task_id: "t" }])
    expect(stop.call(result(:not_running, record: ended))).to eq([409, { error: "not_running", status: "failed", task_id: "t" }])
    expect(stop.call(result(:not_found))).to eq([404, { error: "task_not_found", task_id: "t" }])
    expect(stop.call(result(:failed, error: "Error: no"))).to eq([500, { error: "bridge_error", detail: "Error: no" }])
  end
end
