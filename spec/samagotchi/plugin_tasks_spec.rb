# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin_tasks"
require "samagotchi/tools/registry"

RSpec.describe Samagotchi::PluginTasks do
  let(:events) { [] }
  let(:cards) { [] }
  let(:tasks) do
    described_class.new(
      clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
      synchronize_events: ->(&block) { block.call },
      announce: ->(event) { events << event },
      emit: ->(*) {},
      show_card: ->(**card) { cards << card },
      tools: -> { Samagotchi::Tools::Registry.new },
      notify: ->(*) {},
      tools_changed: -> {}
    )
  end

  def add(label, bundle: "one", quiet: false, provides_tools: false, &block)
    tasks.add(bundle: bundle, label: label, plugin_label: "plugin.rb", quiet: quiet,
              provides_tools: provides_tools, timeout: 1, &block)
    tasks.tasks.last
  end

  def join_all
    tasks.tasks.filter_map(&:thread).each { |thread| join!(thread, "plugin init task") }
  end

  it "PluginTasks#swap_bundle replaces one bundle's tasks and leaves another bundle's untouched" do
    add("one", bundle: "one") {}
    add("two", bundle: "two") {}
    replacement = tasks.build(bundle: "one", label: "new", plugin_label: "plugin.rb",
                              provides_tools: false, quiet: false, timeout: 1) {}

    old = tasks.swap_bundle("one", [replacement])

    expect(old.map(&:label)).to eq(["one"])
    expect(tasks.tasks.map(&:label)).to eq(%w[two new])
  end

  it "PluginTasks#restore_bundle puts the old tasks back and removes the new ones" do
    old = add("old") {}
    replacement = tasks.build(bundle: "one", label: "new", plugin_label: "plugin.rb",
                              provides_tools: false, quiet: false, timeout: 1) {}
    tasks.swap_bundle("one", [replacement])

    tasks.restore_bundle("one", [old])

    expect(tasks.tasks).to eq([old])
  end

  it "PluginTasks ids never repeat after a swap and a restore" do
    first = add("first") {}
    replacement = tasks.build(bundle: "one", label: "new", plugin_label: "plugin.rb",
                              provides_tools: false, quiet: false, timeout: 1) {}
    tasks.swap_bundle("one", [replacement])
    tasks.restore_bundle("one", [first])
    later = tasks.build(bundle: "one", label: "later", plugin_label: "plugin.rb",
                        provides_tools: false, quiet: false, timeout: 1) {}

    expect([first.id, replacement.id, later.id].uniq.size).to eq(3)
  end

  it "PluginTasks#replace removes a pending task and marks a running one :replaced, cancelling its controller" do
    pending = add("pending") {}
    gate = Queue.new
    running = add("running") { gate.pop }
    tasks.replace([pending])
    tasks.start!
    wait_for("the task to run") { running.state == :running }

    tasks.replace([running])

    expect(tasks.tasks).not_to include(pending)
    expect(pending.state).to eq(:pending)
    expect(running.state).to eq(:replaced)
    expect(running.cancel.cancelled?).to be(true)
    gate << :done
    join_all
  end

  it "replacing a :starting task before its thread runs announces no start, calls no block and shows no card" do
    called = false
    task = add("starting") { called = true; raise "should not run" }
    task.state = :starting

    tasks.replace([task])
    tasks.send(:run, task)

    expect(events.map { |event| event[:type] }).not_to include(:plugin_init_started)
    expect(called).to be(false)
    expect(cards).to be_empty
  end

  it "a replaced task that is not quiet announces one plugin_init_finished 'replaced by a reload', and its later end announces nothing and shows no card" do
    gate = Queue.new
    task = add("busy") { gate.pop; raise "late" }
    tasks.start!
    wait_for("the task to run") { task.state == :running }

    tasks.replace([task])
    gate << :done
    join_all

    finished = events.select { |event| event[:type] == :plugin_init_finished }
    expect(finished.map { |event| event[:summary] }).to eq(["replaced by a reload"])
    expect(cards).to be_empty
  end

  it "a replaced quiet task announces nothing at the replace or at its end" do
    gate = Queue.new
    task = add("quiet", quiet: true) { gate.pop; raise "late" }
    tasks.start!
    wait_for("the task to run") { task.state == :running }

    tasks.replace([task])
    gate << :done
    join_all

    expect(events).to be_empty
    expect(cards).to be_empty
  end

  it "#await does not wait for a replaced task that provides tools" do
    gate = Queue.new
    task = add("tools", provides_tools: true) { gate.pop }
    tasks.start!
    wait_for("the task to run") { task.state == :running }
    tasks.replace([task])

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect(tasks.await).to be(false)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.2
    gate << :done
    join_all
  end

  it "#running does not list a replaced task" do
    gate = Queue.new
    task = add("busy") { gate.pop }
    tasks.start!
    wait_for("the task to run") { task.state == :running }
    tasks.replace([task])

    expect(tasks.running).to be_empty
    gate << :done
    join_all
  end

  it "shutdown after a reload cancels and joins a replaced task's thread" do
    seen = Queue.new
    task = add("busy") do
      seen << :started
      wait_for("cancellation", timeout: 2) { task.cancelled? }
      seen << :cancelled
    end
    tasks.start!
    pop!(seen, "the task to start")
    wait_for("the task to run") { task.state == :running }
    tasks.replace([task])

    threads = tasks.shut_down!
    threads.each { |thread| join!(thread, "replaced plugin init task") }

    expect(pop!(seen, "the task to see cancellation")).to eq(:cancelled)
    expect(task.thread).not_to be_alive
  end
end
