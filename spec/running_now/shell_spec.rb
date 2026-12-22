# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_now/shell"
require "samagotchi/worker/shell_stop"

RSpec.describe Samagotchi::RunningNow::Shell do
  let(:shell_stop) { Samagotchi::Worker::ShellStop.new }
  let(:command) { { command_id: "c1", client_id: "web:1", line: "!bundle install", at: "2026-12-23T10:00:00.000Z" } }

  def source(running, **opts)
    described_class.new(running: -> { running }, stop: shell_stop.method(:stop), stopping: shell_stop.method(:stopping?),
                        now: -> { Time.iso8601("2026-12-23T10:00:34Z") }, **opts)
  end

  it "gives the command that runs: its line, who sent it, its time, and that the next message waits for it" do
    expect(source(command).jobs).to contain_exactly(
      have_attributes(id: "command:c1", backend: :process, actor: "client", label: "!bundle install", state: :running,
                      elapsed_ms: 34_000, blocks: :message, stop: true, pid: nil)
    )
    expect(source(command.merge(author: "p:g1")).jobs.first.actor).to eq("p:g1")
    expect(source(nil).jobs).to eq([])
  end

  it "stops the command it names and no other, and then says stopping until it has ended" do
    source = source(command)
    states = shell_stop.run("c1") do |cancellation|
      before = source.jobs.map(&:state)
      wrong = source.stop("c2").outcome
      still = cancellation.cancelled?
      right = source.stop("c1").outcome
      [before, wrong, still, right, cancellation.cancelled?, source.jobs.map(&:state)]
    end

    expect(states).to eq([[:running], :not_running, false, :requested, true, [:stopping]])
    expect(source.stop("c1").outcome).to eq(:not_running)
    expect(shell_stop.stopping?("c1")).to be(false)
  end

  it "says it can't stop one where the worker has no such stop" do
    source = source(command, stop: nil, stopping: nil)

    expect(source.jobs.first).to have_attributes(state: :running, stop: false)
    expect([source.stoppable?, source.stop("c1").outcome]).to eq([false, :unavailable])
  end
end
