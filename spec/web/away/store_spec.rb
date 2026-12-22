# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"

require "samagotchi/web/away/store"

# web_away.json (Web::Away::Store): when the owner was last here and the list
# that waits for them, kept beside the sessions folder.
RSpec.describe Samagotchi::Web::Away::Store do
  around do |example|
    Dir.mktmpdir("away-store") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  let(:state_dir) { File.join(@tmp, "samagotchi", "sessions") }
  let(:store) { described_class.new(state_dir: state_dir) }
  let(:path) { File.join(@tmp, "samagotchi", "web_away.json") }
  let(:here) { Time.utc(2026, 12, 22, 12, 0, 0) }
  let(:list) do
    described_class::List.new(since: here, shown_at: here + 7200, session: "aaaa-1", draft: true, opened: ["cccc-3"], more: 2,
                              rows: [%w[aaaa-1 middle], %w[bbbb-2 finished]])
  end
  let(:note) { described_class::Note.new(here: here + 7200, session: "cccc-3", draft: false, list: list) }

  def write(text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  it "has no note without a file, and makes none by reading" do
    expect(store.read).to be_nil
    store.update { |found| found }
    expect(File.exist?(path)).to be(false)
  end

  it "keeps a note whole: ids, times and flags, for the owner's eyes only (0600)" do
    store.update { note }

    expect(store.read).to eq(note)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(JSON.parse(File.read(path))).to eq(
      "v" => 1, "here" => "2026-12-22T14:00:00.000Z", "session" => "cccc-3", "draft" => false,
      "list" => { "since" => "2026-12-22T12:00:00.000Z", "shown_at" => "2026-12-22T14:00:00.000Z", "session" => "aaaa-1",
                  "draft" => true, "opened" => ["cccc-3"], "more" => 2, "rows" => [%w[aaaa-1 middle], %w[bbbb-2 finished]] }
    )
  end

  it "writes nothing when the block gives back the same note" do
    store.update { note }
    before = File.stat(path)
    store.update(&:itself)
    store.update { |found| found.with(here: found.here + 0.0004) } # below the file's millisecond
    expect(File.stat(path).ino).to eq(before.ino)
  end

  it "takes a broken file as none, says so once without its text, and writes over it" do
    allow(Samagotchi::Log).to receive(:warn)
    ["{ broken secret", "[]", "{}", '{"v":1,"here":"soon"}', '{"v":1,"here":7}'].each do |text|
      write(text)
      expect(described_class.new(state_dir: state_dir).read).to be_nil, text
    end
    expect(Samagotchi::Log).to have_received(:warn).exactly(5).times.with(:web, "away_unreadable", error: a_kind_of(String))

    2.times { store.read }
    expect(Samagotchi::Log).to have_received(:warn).exactly(6).times
    store.update { note }
    expect(store.read).to eq(note)
  end

  it "ignores keys it doesn't know and rows it can't use (a newer chi's file)" do
    write(JSON.generate("v" => 2, "here" => here.iso8601, "mood" => 1, "session" => "../x", "draft" => "yes",
                        "list" => { "since" => here.iso8601, "shown_at" => here.iso8601, "opened" => 3, "more" => -1, "new" => {},
                                    "rows" => [%w[a-1 need], %w[b-2 someday], ["../etc", "need"], "x", [1, 2]] }))

    found = store.read
    expect(found).to have_attributes(here: here, session: nil, draft: false)
    expect(found.list).to have_attributes(rows: [%w[a-1 need]], opened: [], more: 0, session: nil, draft: false)

    write(JSON.generate("v" => 1, "here" => here.iso8601, "list" => { "rows" => [] }))
    expect(store.read.list).to be_nil
  end

  it "keeps a time in the future as it is (Away decides)" do
    write(JSON.generate("v" => 1, "here" => "2099-01-01T00:00:00Z"))
    expect(store.read.here).to eq(Time.utc(2099))
  end

  it "gives up on a lock held elsewhere after about a second, and writes nothing" do
    store.update { note }
    ready, held = IO.pipe
    pid = fork do
      File.open(File.join(File.dirname(path), described_class::LOCK), File::RDWR | File::CREAT) do |lock|
        lock.flock(File::LOCK_EX)
        held.puts("held")
        sleep # sleep-ok: holds the lock until it is killed
      end
    end
    ready.gets
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect do
      Timeout.timeout(5) { store.update { |found| found.with(draft: true) } } # timeout-ok: a hang guard, it returns by itself
    end.to raise_error(described_class::Busy)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.9, 3)
    expect(store.read).to eq(note)
  ensure
    Process.kill(:KILL, pid)
    Process.wait(pid)
  end

  it "never loses an update of two processes at once" do
    store.update { note.with(list: list.with(more: 0)) }
    pids = Array.new(2) do
      fork do
        20.times { described_class.new(state_dir: state_dir).update { |found| found.with(list: found.list.with(more: found.list.more + 1)) } }
        exit!(0)
      end
    end
    pids.each { |pid| Process.wait(pid) }
    expect(store.read.list.more).to eq(40)
  end
end
