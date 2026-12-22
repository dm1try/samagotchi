# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"

# Engine#shutdown (plan P5): the worker's and a one-shot's way out.
RSpec.describe "Engine#shutdown" do
  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:engine) { Samagotchi::Engine.new(client: instance_double(Samagotchi::Client), plugins: false) }
  let(:log) { Queue.new }

  def add_service(name)
    engine.instance_variable_get(:@services).add(
      Samagotchi::Plugin::Service.new(name) { |svc| svc.on_stop { log << "stop #{name}" } }
    ).tap(&:value)
  end

  def drained = Array.new(log.size) { log.pop }

  it "waits for the running anytime commands, then stops the services newest first" do
    add_service("a")
    add_service("b")
    engine.spawn_anytime do
      sleep(0.2) # sleep-ok: a slow command, which the shutdown waits for
      log << "command done"
    end
    engine.shutdown
    expect(drained).to eq(["command done", "stop b", "stop a"])
  end

  it "names an anytime command's thread with the name given, plainly without one" do
    names = [engine.spawn_anytime("/btw") { Thread.current.name }, engine.spawn_anytime { Thread.current.name }].map(&:value)
    expect(names).to eq(["anytime-command:/btw", "anytime-command"])
  end

  it "waits at most join_timeout for an anytime command that doesn't end" do
    add_service("a")
    gate = Queue.new
    thread = engine.spawn_anytime { gate.pop }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    engine.shutdown(join_timeout: 0.2)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(1)
    expect(drained).to eq(["stop a"])
    expect(thread).to be_alive
    gate << true
    thread.join
  end

  it "ends a turn-end warm-up still running" do
    warmup = engine.instance_variable_get(:@prompt_warmup)
    expect(warmup).to receive(:stop).once.and_call_original
    engine.shutdown
  end

  it "settles pending task leftovers on shutdown" do
    expect(Samagotchi::Tools::TaskRuntime).to receive(:settle_pending!).with(timeout: a_value > 0).and_call_original
    engine.shutdown
  end

  it "stops the idle jobs, and runs once" do
    scheduler = engine.instance_variable_get(:@idle_scheduler)
    add_service("a")
    expect(scheduler).to receive(:stop).once
    engine.shutdown
    engine.shutdown
    expect(drained).to eq(["stop a"])
  end
end
