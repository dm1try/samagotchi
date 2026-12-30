# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/owner_lock"

RSpec.describe Samagotchi::OwnerLock do
  let(:dir) { Dir.mktmpdir("owner-lock-spec") }

  after { FileUtils.rm_rf(dir) }

  # Hold the lock in a forked child until the returned writer is closed.
  def hold_in_child(kind: "worker")
    lock_dir = dir # evaluate the let before forking, or the child gets its own
    reader, writer = IO.pipe
    ready_r, ready_w = IO.pipe
    pid = fork do
      writer.close
      ready_r.close
      lock = described_class.acquire(lock_dir, kind: kind, wait: 0)
      ready_w.write(lock ? "ok" : "no")
      ready_w.close
      reader.read # block until the parent closes the writer
      exit!(0)
    end
    reader.close
    ready_w.close
    expect(ready_r.read).to eq("ok")
    ready_r.close
    [pid, writer]
  end

  it "records the owner's pid and kind while held, and nothing once released" do
    lock = described_class.acquire(dir, kind: "tui")

    expect(lock).not_to be_nil
    expect(described_class.owner(dir)).to have_attributes(pid: Process.pid, kind: "tui")

    lock.release
    expect(described_class.owner(dir)).to be_nil
  end

  # The reader found it held; the holder empties the record and lets go before
  # the reader reads it.
  it "reports no owner when the holder lets go between the look at the lock and the read of its record" do
    lock = described_class.acquire(dir, kind: "migrating")
    reads = 0
    allow(File).to receive(:read).and_wrap_original do |original, path, *args|
      lock.release if path.to_s == described_class.path(dir) && (reads += 1) == 1
      original.call(path, *args)
    end

    expect(described_class.owner(dir)).to be_nil
    expect(reads).to eq(1)
  end

  it "lets go of the lock when its record can't be emptied" do
    lock = described_class.acquire(dir, kind: "worker")
    file = lock.instance_variable_get(:@file)
    allow(file).to receive(:truncate).and_raise(Errno::ENOSPC)

    lock.release

    expect(file).to be_closed
    expect(described_class.owner(dir)).to be_nil
  end

  it "reports no owner when there is no lock file" do
    expect(described_class.owner(dir)).to be_nil
  end

  it "reads a session's owner by id in the state dir it is given (.for_session)" do
    id = "0f0e0d0c-0000-4000-8000-000000000001"
    expect(described_class.for_session(id, state_dir: dir)).to be_nil

    lock = described_class.acquire(File.join(dir, id), kind: "worker")
    expect(described_class.for_session(id, state_dir: dir)).to have_attributes(pid: Process.pid, kind: "worker")
  ensure
    lock&.release
  end

  it "refuses a second owner after waiting, and the probe leaves the holder's lock intact" do
    pid, release = hold_in_child(kind: "worker")

    expect(described_class.acquire(dir, kind: "worker", wait: 0.3)).to be_nil
    expect(described_class.owner(dir)).to have_attributes(pid: pid, kind: "worker")
    # Probing again still sees it held: a probe never releases the owner's lock.
    expect(described_class.owner(dir)).to have_attributes(kind: "worker")

    release.close
    Process.wait(pid)
    expect(described_class.acquire(dir, kind: "worker", wait: 0)).not_to be_nil
  end

  it "conflicts within one process too (a second open file description)" do
    first = described_class.acquire(dir, kind: "tui")
    expect(described_class.acquire(dir, kind: described_class::DELETING, wait: described_class::PROBE_WAIT)).to be_nil
    expect(described_class.owner(dir)).to have_attributes(kind: "tui")
    first.release
  end

  it "waits out an owner's shared probe for a delete lock" do
    ready = Queue.new
    go = Queue.new
    go_sent = false
    probe = Thread.new do
      File.open(described_class.path(dir), File::RDWR | File::CREAT, 0o644) do |file|
        file.flock(File::LOCK_SH)
        ready << true
        # Hold the shared lock until the main thread is ready to release it:
        # the check that follows must see the lock still held, deterministically.
        go.pop
        # Hold briefly: a real probe holds LOCK_SH for microseconds and the
        # spec only needs acquire's FIRST try to fail, so the hold is a few ms
        # (well under one RETRY_INTERVAL) that releases within the acquire
        # window even with scheduler overshoot on a slow CI runner.
        sleep(0.01) # sleep-ok: the brief shared-probe hold is the behaviour
      end
    end
    ready.pop
    # The probe must still hold the shared lock when acquire starts: a second
    # File object cannot take LOCK_EX while the probe holds LOCK_SH. That makes
    # the spec's first acquire try fail for real, not by falling through.
    File.open(described_class.path(dir), File::RDWR | File::CREAT, 0o644) do |probe_file|
      expect(probe_file.flock(File::LOCK_EX | File::LOCK_NB)).to be_falsey
    end
    go << true
    go_sent = true
    lock = described_class.acquire(dir, kind: described_class::DELETING, wait: described_class::PROBE_WAIT)

    expect(lock).not_to be_nil
  ensure
    # An expectation may have failed before the probe was released: unblock it
    # so the join! below never hangs.
    go << true unless go_sent
    lock&.release
    join!(probe, "the owner probe") if probe
  end

  it "is not inherited by a detached grandchild that outlives the owner" do
    lock_dir = dir
    grandchild_file = File.join(lock_dir, "grandchild.pid")
    owner = fork do
      described_class.acquire(lock_dir, kind: "worker", wait: 0)
      gc = Process.spawn("sleep", "5", pgroup: true, out: File::NULL, err: File::NULL)
      Process.detach(gc)
      File.write(grandchild_file, gc.to_s)
      exit!(0)
    end
    Process.wait(owner)
    grandchild = File.read(grandchild_file).to_i

    begin
      expect(Process.kill(0, grandchild)).to eq(1) # still running
      expect(described_class.owner(dir)).to be_nil
    ensure
      Process.kill("KILL", grandchild) rescue nil
    end
  end

  describe "a leaving worker (.await_release)" do
    let(:clock) { [100.0] }
    let(:ticks) { [] }

    # A clock the sleeper moves; +on_sleep+ runs at each look.
    def await(on_sleep: nil, **)
      sleeper = lambda do |seconds|
        ticks << seconds
        clock[0] += seconds
        on_sleep&.call(ticks.size)
      end
      described_class.await_release(dir, clock: -> { clock[0] }, sleeper: sleeper, **)
    end

    it "is marked in the lock file, with its leave's budget, and the record kept" do
      lock = described_class.acquire(dir, kind: "worker")
      expect(described_class.owner(dir)).to have_attributes(leaving?: false)

      lock.mark_leaving(wait: 30)

      expect(described_class.owner(dir)).to have_attributes(pid: Process.pid, kind: "worker", leaving?: true, leave_wait: 30.0)
      expect(described_class.owner(dir).leave_left).to be_within(1).of(30)
      lock.release
    end

    it "is not read as the next owner's before that one wrote its record" do
      lock = described_class.acquire(dir, kind: "worker")
      lock.mark_leaving(wait: 30)
      lock.release

      File.open(described_class.path(dir), File::RDWR) do |file| # the next owner, as .acquire has it first
        file.flock(File::LOCK_EX)
        expect(described_class.owner(dir)).to have_attributes(pid: nil, leaving?: false)
      end
    end

    it "waits for the release, saying so once" do
      lock = described_class.acquire(dir, kind: "worker")
      lock.mark_leaving(wait: 30)
      seen = []

      result = await(on_wait: ->(owner) { seen << owner.pid }, on_sleep: ->(n) { lock.release if n == 3 })

      expect(result).to eq(:released)
      expect(seen).to eq([Process.pid])
      expect(ticks.size).to eq(3)
    end

    it "gives up after its leave's budget and the margin, still held" do
      lock = described_class.acquire(dir, kind: "worker")
      lock.mark_leaving(wait: 2)

      expect(await(margin: 1, now: -> { Time.now })).to eq(:timeout)
      expect(clock[0] - 100.0).to be_within(described_class::RELEASE_POLL + 0.1).of(3)
      lock.release
    end

    # A worker's teardown marks again after its leave (a restart's 0): the
    # later end wins, a sooner one changes nothing.
    it "keeps the later end when marked again" do
      lock = described_class.acquire(dir, kind: "worker")
      at = Time.now
      lock.mark_leaving(wait: 0, now: at)
      lock.mark_leaving(wait: 20, now: at + 1)
      expect(described_class.owner(dir)).to have_attributes(leave_wait: 20.0)
      expect(described_class.owner(dir).leave_left(at + 1)).to be_within(0.01).of(20)

      lock.mark_leaving(wait: 5, now: at + 2)
      expect(described_class.owner(dir)).to have_attributes(leave_wait: 20.0)
      expect(described_class.owner(dir).leave_left(at + 2)).to be_within(0.01).of(19)
      lock.release
    end

    # A restart's successor may take the lock between two looks: the one
    # waited for let go, so the wait ends then, not at its deadline.
    it "is released at once when a new owner took the lock between looks" do
      lock = described_class.acquire(dir, kind: "worker")
      lock.mark_leaving(wait: 3)
      successor = nil

      result = await(margin: 1, now: -> { Time.now }, on_sleep: lambda { |n|
        next unless n == 1

        lock.release
        successor = described_class.acquire(dir, kind: "worker")
      })

      expect(result).to eq(:released)
      expect(ticks.size).to eq(1)
    ensure
      successor&.release
    end

    it "waits out a later mark seen while it waits" do
      lock = described_class.acquire(dir, kind: "worker")
      lock.mark_leaving(wait: 0)

      result = await(margin: 1, now: -> { Time.now }, on_sleep: ->(n) { lock.mark_leaving(wait: 20) if n == 2 })

      expect(result).to eq(:timeout)
      expect(clock[0] - 100.0).to be > 20
      lock.release
    end

    it "returns at once for an owner that isn't leaving, a one-turn chi run, or none" do
      expect(await).to eq(:not_leaving)
      worker = described_class.acquire(dir, kind: "worker")
      expect(await(on_wait: ->(_) { raise "no line" })).to eq(:not_leaving)
      worker.release
      tui = described_class.acquire(dir, kind: "tui")
      expect(await).to eq(:not_leaving)
      tui.release
      expect(ticks).to be_empty
    end
  end

  # A storage migration (`chi sessions migrate`, StorageMigration) holds the
  # lock as MIGRATING for the milliseconds it converts the session's file.
  # Readers that decide on the session wait it out (.settled) and then read
  # the session as it is after; one still held past the wait is refused as a
  # migration (MIGRATING_BUSY), never as a worker's.
  describe ".settled (waiting a migrating holder out)" do
    it "returns no holder at once when the lock is free" do
      expect(described_class.settled(dir)).to be_nil
    end

    it "returns a holder that is not migrating at once" do
      lock = described_class.acquire(dir, kind: "worker")
      expect(described_class.settled(dir)).to have_attributes(pid: Process.pid, kind: "worker")
      lock.release
    end

    it "waits for a migrating holder to let go, then reads the session as it is after" do
      lock = described_class.acquire(dir, kind: described_class::MIGRATING)
      releaser = Thread.new do
        sleep 0.2 # sleep-ok: the hold itself — a migration letting go after a moment
        lock.release
      end
      expect(described_class.settled(dir)).to be_nil
    ensure
      join!(releaser, "the migration's release") if releaser
    end

    it "returns a holder still migrating past the wait, for the caller to refuse as a migration" do
      stub_const("#{described_class}::MIGRATING_WAIT", 0.1)
      lock = described_class.acquire(dir, kind: described_class::MIGRATING)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      owner = described_class.settled(dir)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(owner).to have_attributes(kind: described_class::MIGRATING)
      expect(elapsed).to be >= 0.1
      lock.release
    end
  end
end
