# frozen_string_literal: true

require "spec_helper"
require "open3"
require "samagotchi/plugin/service"

RSpec.describe Samagotchi::Plugin::Service do
  it "starts on first #value, once, and gives what its block returned" do
    starts = 0
    service = described_class.new("b:srv") { starts += 1; :client }
    expect(service.state).to eq(:idle)
    expect(service.value).to eq(:client)
    expect(service.value).to eq(:client)
    expect(starts).to eq(1)
    expect(service).to be_running
  end

  it "runs its on_stop callbacks newest first, once, and never starts again" do
    log = []
    service = described_class.new("b:srv") do |svc|
      svc.on_stop { log << :first }
      svc.on_stop { log << :second }
      :client
    end
    service.value
    service.stop
    service.stop
    expect(log).to eq(%i[second first])
    expect(service.state).to eq(:stopped)
    expect { service.value }.to raise_error(described_class::Stopped, /b:srv is stopped/)
  end

  it "passes the stop's reason to a one-argument on_stop callback, and ignores it for a callback with none" do
    log = []
    service = described_class.new("b:srv") do |svc|
      svc.on_stop { log << :old }
      svc.on_stop { |reason| log << [:new, reason] }
      :client
    end
    service.value
    service.stop(:reload)
    expect(log).to eq([%i[new reload], :old])
    expect(service.state).to eq(:stopped)
  end

  describe "#process=" do
    let(:service) { described_class.new("mcp:chrome") { :client } }
    let(:children) { [] }

    after { children.each { |child| finish(child) } }

    def child = Open3.popen3("cat").tap { |started| children << started }

    def finish(child)
      child.first(3).each { |io| io.close unless io.closed? }
      join!(child.last, "a child process")
    end

    it "is what runs, with its pid and time, while its waiter lives; another one starts the time again" do
      expect(service.running_process).to be_nil
      first = child
      allow(service).to receive(:monotonic_now).and_return(100.0)
      service.process = first.last
      allow(service).to receive(:monotonic_now).and_return(160.0)
      expect(service.running_process).to eq(pid: first.last.pid, elapsed_ms: 60_000)

      finish(first)
      expect(service.running_process).to be_nil

      second = child
      service.process = second.last
      expect(service.running_process).to eq(pid: second.last.pid, elapsed_ms: 0)
    end

    it "takes a bundle's own word for it: an object with alive? and a pid, which may be unknown" do
      server = Struct.new(:up, :pid) { alias_method :alive?, :up }.new(true, nil)
      service.process = server
      expect(service.running_process).to include(pid: nil, elapsed_ms: be_between(0, 5000))
      server.up = false
      expect(service.running_process).to be_nil
    end

    it "refuses what can't say whether it runs" do
      [Thread.current, 4242, nil].each do |other|
        expect { service.process = other }
          .to raise_error(ArgumentError, "service mcp:chrome: process= takes the waiter thread of Open3.popen3 or Process.detach, " \
                                         "or an object with pid and alive?")
      end
    end

    it "is read while a start still runs" do
      gate = Thread::Queue.new
      started = Thread::Queue.new
      waiter = child.last
      slow = described_class.new("mcp:slow") do |svc|
        svc.process = waiter
        started << true
        gate.pop
      end
      start = Thread.new { slow.value }
      started.pop(timeout: 5)

      read = Thread.new { slow.running_process }
      expect(join!(read, "a read during a start", timeout: 5).value).to include(pid: waiter.pid)
    ensure
      gate&.close
      join!(start, "the start") if start
    end
  end

  it "stops a service that never started without running anything" do
    service = described_class.new("b:srv") { raise "never" }
    service.stop
    expect(service.state).to eq(:stopped)
  end

  it "stays idle when its block raises, after running the on_stop callbacks given so far, and tries again" do
    log = []
    tries = 0
    service = described_class.new("b:srv") do |svc|
      tries += 1
      svc.on_stop { log << tries }
      raise "spawn failed" if tries == 1

      :client
    end
    expect { service.value }.to raise_error(RuntimeError, "spawn failed")
    expect(log).to eq([1])
    expect(service.state).to eq(:idle)
    expect(service.value).to eq(:client)
  end

  it "logs a stop callback that raises, and the rest still run" do
    log = []
    service = described_class.new("b:srv") do |svc|
      svc.on_stop { log << :ran }
      svc.on_stop { raise "boom" }
      :client
    end
    service.value
    expect(Samagotchi::Log).to receive(:warn).with(:plugins, "service_stop_failed", hash_including(msg: "boom"))
    service.stop
    expect(log).to eq([:ran])
  end
end

RSpec.describe Samagotchi::Plugin::Services do
  it "stops its services newest first" do
    log = []
    services = described_class.new
    %w[a b c].each do |name|
      services.add(Samagotchi::Plugin::Service.new(name) { |svc| svc.on_stop { log << name } }).value
    end
    services.stop_all
    expect(log).to eq(%w[c b a])
  end

  it "passes the stop's reason to every service in stop_all" do
    log = []
    services = described_class.new
    %w[a b].each do |name|
      services.add(Samagotchi::Plugin::Service.new(name) { |svc| svc.on_stop { |reason| log << [name, reason] } }).value
    end
    services.stop_all(:reload)
    expect(log).to eq([["b", :reload], ["a", :reload]])
  end

  it "swaps one bundle's services in place and restores them without touching another bundle" do
    services = described_class.new
    old_a = Samagotchi::Plugin::Service.new("a:old", bundle: "a") { :old_a }
    other = Samagotchi::Plugin::Service.new("b:other", bundle: "b") { :other }
    old_b = Samagotchi::Plugin::Service.new("a:second", bundle: "a") { :old_b }
    new_a = Samagotchi::Plugin::Service.new("a:new", bundle: "a") { :new_a }
    [old_a, other, old_b].each { |service| services.add(service) }

    expect(services.swap_bundle("a", [new_a])).to eq([old_a, old_b])
    expect(services.to_a).to eq([new_a, other])

    services.restore_bundle("a", [old_a, old_b])
    expect(services.to_a).to eq([old_a, other, old_b])
  end
end
