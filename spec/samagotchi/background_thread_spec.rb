# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/background_thread"

RSpec.describe Samagotchi::BackgroundThread do
  let(:log) { Samagotchi::Log }

  before do
    allow(log).to receive(:info).and_call_original
    allow(log).to receive(:exception).and_call_original
  end

  # A body that waits for the example's go, so the example reads the thread
  # before its body has run.
  def gated(gate, name: "spec-gated", kind: :one_shot, **options)
    described_class.start(name, area: :worker, kind: kind, **options) { SpecWaiting.pop!(gate, "the example's go", timeout: 30) }
  end

  it "marks, names and sets the priority and reporting before start returns, the body not yet run" do
    gate = Queue.new
    ran = false
    thread = described_class.start("audience:toy", area: :bridge, kind: :loop, priority: -3, report_on_exception: false) do
      SpecWaiting.pop!(gate, "the example's go", timeout: 30)
      ran = true
    end

    expect(ran).to be(false)
    expect(thread.name).to eq("audience:toy")
    expect(thread.priority).to eq(-3)
    expect(thread.report_on_exception).to be(false)
    expect(Thread.list.select { |each| each.name.to_s.start_with?("audience") }).to eq([thread])
    info = described_class.info(thread)
    expect(info).to have_attributes(name: "audience:toy", kind: :loop, area: :bridge)
    expect(info.started_at).to be_a(Float)
    gate << :go
    join!(thread, "the gated loop")
    expect(ran).to be(true)
  end

  it "leaves the priority and reporting as Thread.new does when not given" do
    gate = Queue.new
    thread = gated(gate)

    expect(thread.priority).to eq(Thread.current.priority)
    expect(thread.report_on_exception).to eq(Thread.report_on_exception)
  ensure
    gate << :go
    join!(thread, "the gated one-shot")
  end

  it "has no mark on a raw thread" do
    thread = Thread.new { :raw }
    join!(thread, "the raw thread")

    expect(described_class.info(thread)).to be_nil
  end

  it "writes loop_ended when a loop's block returns, and passes its value" do
    thread = described_class.start("spec-loop", area: :web, kind: :loop) { :done }
    join!(thread, "the loop")

    expect(thread.value).to eq(:done)
    expect(log).to have_received(:info).with(:web, "loop_ended", thread: "spec-loop")
    expect(log).not_to have_received(:exception)
  end

  it "writes loop_died when a loop raises, and still raises from join" do
    error = RuntimeError.new("boom")
    thread = described_class.start("spec-loop", area: :web, kind: :loop, report_on_exception: false) { raise error }

    expect { join!(thread, "the dying loop") }.to raise_error(error)
    expect(log).to have_received(:exception).with(:web, "loop_died", error, thread: "spec-loop")
    expect(log).not_to have_received(:info).with(:web, "loop_ended", anything)
  end

  it "records a loop's death of a non-StandardError too" do
    error = NoMemoryError.new("gone")
    thread = described_class.start("spec-loop", area: :web, kind: :loop, report_on_exception: false) { raise error }

    expect { join!(thread, "the dying loop") }.to raise_error(error)
    expect(log).to have_received(:exception).with(:web, "loop_died", error, thread: "spec-loop")
  end

  it "writes nothing for a one-shot, returning or raising: its caller gets the error" do
    done = described_class.start("spec-once", area: :web, kind: :one_shot) { 42 }
    failed = described_class.start("spec-once", area: :web, kind: :one_shot, report_on_exception: false) { raise "boom" }

    expect(done.value).to eq(42)
    expect { join!(failed, "the failing one-shot") }.to raise_error(RuntimeError, "boom")
    expect(log).not_to have_received(:info).with(:web, "loop_ended", anything)
    expect(log).not_to have_received(:exception)
  end

  it "writes nothing when a loop is killed" do
    gate = Queue.new
    thread = gated(gate, kind: :loop)
    thread.kill
    join!(thread, "the killed loop")

    expect(log).not_to have_received(:info).with(:worker, "loop_ended", anything)
    expect(log).not_to have_received(:exception)
  end

  # Run on the example's own thread: a thread's escaping SystemExit is
  # raised again in the main thread, which would end the rspec run.
  it "records a loop's exit as loop_died and raises it on" do
    name = Thread.current.name
    body = described_class.method(:run)

    expect { body.call("spec-exit", :loop, :worker, -> { exit 3 }) }.to raise_error(SystemExit)
    expect(log).not_to have_received(:info).with(:worker, "loop_ended", anything)
    expect(log).to have_received(:exception).once.with(:worker, "loop_died", an_instance_of(SystemExit), thread: "spec-exit")
  ensure
    Thread.current.name = name
  end

  it "raises a loop's signal on without a record" do
    name = Thread.current.name
    body = described_class.method(:run)

    expect { body.call("spec-signal", :loop, :worker, -> { raise SignalException, "TERM" }) }.to raise_error(SignalException)
    expect(log).not_to have_received(:info).with(:worker, "loop_ended", anything)
    expect(log).not_to have_received(:exception)
  ensure
    Thread.current.name = name
  end

  it "raises a one-shot's exit on without a record" do
    name = Thread.current.name
    body = described_class.method(:run)

    expect { body.call("spec-exit", :one_shot, :worker, -> { exit 3 }) }.to raise_error(SystemExit)
    expect(log).not_to have_received(:info).with(:worker, "loop_ended", anything)
    expect(log).not_to have_received(:exception)
  ensure
    Thread.current.name = name
  end

  it "refuses an unknown kind or area, and a missing block, starting no thread" do
    before = Thread.list

    expect { described_class.start("x", area: :worker, kind: :forever) { nil } }.to raise_error(ArgumentError, /kind :forever/)
    expect { described_class.start("x", area: :nowhere, kind: :loop) { nil } }.to raise_error(ArgumentError, /area :nowhere/)
    expect { described_class.start("x", area: :worker, kind: :loop) }.to raise_error(ArgumentError, /block/)
    expect(Thread.list - before).to be_empty
  end

  it "lets Thread.new's ThreadError through" do
    allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")

    expect { described_class.start("x", area: :web, kind: :one_shot) { nil } }.to raise_error(ThreadError)
  end

  describe ".list and .join" do
    it "lists the live marked threads, by exact name, and joins those of a name, returning the ones still alive" do
      first_gate = Queue.new
      second_gate = Queue.new
      other_gate = Queue.new
      first = gated(first_gate, name: "spec-pair")
      second = gated(second_gate, name: "spec-pair")
      other = gated(other_gate, name: "spec-pair:other")
      raw = Thread.new { SpecWaiting.pop!(other_gate, "the example's go", timeout: 30) }
      raw.name = "spec-pair"

      expect(described_class.list(name: "spec-pair")).to contain_exactly(first, second)
      expect(described_class.list).to include(first, second, other)
      expect(described_class.list).not_to include(raw)

      first_gate << :go
      expect(described_class.join("spec-pair", timeout: 0.2)).to eq([second])
      expect(first).not_to be_alive

      second_gate << :go
      expect(described_class.join("spec-pair", timeout: 5)).to eq([])
      expect(described_class.list(name: "spec-pair")).to eq([])
    ensure
      [first_gate, second_gate].each { |gate| gate << :go }
      2.times { other_gate << :go }
      [first, second, other, raw].compact.each { |thread| join!(thread, "a listed thread") }
    end
  end

  describe ".snapshot" do
    it "groups marked threads by their name's prefix and raw ones by creation site, with frames as asked" do
      gate = Queue.new
      toy = gated(gate, name: "audience:toy", kind: :loop)
      two = gated(gate, name: "audience:two", kind: :loop)
      raw = Thread.new { SpecWaiting.pop!(gate, "the example's go", timeout: 30) }
      raw_line = __LINE__ - 1
      wait_for("the threads to wait on the gate") { [toy, two, raw].all? { |thread| thread.status == "sleep" } }

      snapshot = described_class.snapshot(frames: 2)
      audience = snapshot[:groups].find { |group| group[:group] == "audience" }
      site = snapshot[:groups].find { |group| group[:group] == "background_thread_spec.rb:#{raw_line}" }

      expect(snapshot[:total]).to eq(Thread.list.size)
      expect(audience).to include(count: 2, kinds: { loop: 2 })
      expect(audience[:threads].map { |row| row[:name] }).to contain_exactly("audience:toy", "audience:two")
      expect(audience[:threads]).to all(include(status: "sleep", area: :worker, age_s: be >= 0))
      expect(audience[:threads].map { |row| row[:frames].size }).to all(be_between(1, 2))
      expect(site).to include(count: 1, kinds: { raw: 1 })
      expect(site[:threads].first).not_to include(:age_s)
      expect(snapshot[:groups].map { |group| group[:count] }).to eq(snapshot[:groups].map { |group| group[:count] }.sort.reverse)
      expect(snapshot[:groups].find { |group| group[:group] == "main" }).to include(count: 1)

      bare = described_class.snapshot(frames: 0)
      expect(bare[:groups].flat_map { |group| group[:threads] }).to all(satisfy { |row| !row.key?(:frames) })
    ensure
      3.times { gate << :go }
      [toy, two, raw].compact.each { |thread| join!(thread, "a snapshot thread") }
    end

    it "keys a lib thread by its path under lib/samagotchi" do
      thread = Thread.new { :raw }
      join!(thread, "the raw thread")
      allow(thread).to receive(:inspect).and_return("#<Thread:0x0001 #{described_class::LIB_ROOT}/samagotchi/web/server.rb:40 sleep>")

      expect(described_class.group_key(thread)).to eq("web/server.rb:40")
    end
  end

  describe ".log_snapshot" do
    it "writes one structured snapshot record and omits frames when frames is zero" do
      gate = Queue.new
      thread = gated(gate, name: "snapshot-log")
      wait_for("the snapshot thread to wait") { thread.status == "sleep" }
      logged = nil
      expect(log).to receive(:info).once do |area, event, payload:, **fields|
        expect([area, event, fields]).to eq([:worker, "threads_read", {}])
        logged = JSON.parse(payload)
      end

      snapshot = described_class.log_snapshot(:worker, "threads_read", frames: 0)
      group = logged.fetch("groups").find { |entry| entry["group"] == "snapshot-log" }
      row = group.fetch("threads").find { |entry| entry["name"] == "snapshot-log" }

      expect(logged.fetch("total")).to eq(snapshot.fetch(:total))
      expect(group).to include("count" => 1, "kinds" => { "one_shot" => 1 })
      expect(row).to include("status" => "sleep", "kind" => "one_shot", "area" => "worker")
      expect(row.fetch("age_s")).to be >= 0
      expect(logged.fetch("groups").flat_map { |entry| entry.fetch("threads") })
        .to all(satisfy { |entry| !entry.key?("frames") })
    ensure
      gate << :go
      join!(thread, "the snapshot log thread") if thread
    end
  end

  it "starts from a Signal.trap handler" do
    started = Queue.new
    previous = Signal.trap("USR2") do
      started << described_class.start("signal:USR2", area: :worker, kind: :one_shot) { :handled }
    end
    Process.kill("USR2", Process.pid)
    thread = pop!(started, "the trap's thread")

    expect(thread.value).to eq(:handled)
    expect(described_class.info(thread)).to have_attributes(name: "signal:USR2", kind: :one_shot)
  ensure
    Signal.trap("USR2", previous || "DEFAULT")
  end
end
