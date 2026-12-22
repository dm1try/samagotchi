# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/running_now/init"
require "support/test_kernel"

RSpec.describe Samagotchi::RunningNow::Init do
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
  let(:source) { described_class.new(tasks: -> { engine.running_init_tasks }) }
  let(:gate) { Thread::Queue.new }

  after do
    gate.close
    engine.shutdown
  end

  def add(label, quiet: false, &block)
    started = Thread::Queue.new
    engine.add_init_task(bundle: "mcp", label: label, plugin_label: "mcp", provides_tools: false, quiet: quiet, timeout: nil) do
      started << true
      block ? yield : gate.pop
    end
    started
  end

  it "gives a setup that runs its bundle, its label and its time, with no stop" do
    started = add("starting servers with token=ghp_#{"a1B2" * 9}")
    expect(source.jobs).to eq([])

    engine.start_init_tasks!
    started.pop(timeout: 5)

    expect(source.jobs).to contain_exactly(
      have_attributes(id: "init:mcp-1", backend: :thread, actor: "mcp", label: a_string_matching(/\Astarting servers with token=(?!ghp_)/),
                      state: :running, elapsed_ms: be_between(0, 5000), stop: false, pid: nil)
    )
  end

  it "leaves out a quiet one, and one that ended" do
    waits = [add("quiet", quiet: true), add("done") { nil }]
    engine.start_init_tasks!
    waits.each { |started| started.pop(timeout: 5) }

    wait_for("the setup to end") { source.jobs.empty? }
  end
end
