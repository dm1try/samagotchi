# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "samagotchi/codex_rollout"

# CodexRollout: whether a Codex SessionStart hook comes from a fresh interactive Codex, read from its rollout's first
# line (checked on Codex 0.172.0). The fixture is a real TUI line 1 (~19 KB; base_instructions' text replaced by filler
# of its size, ids and paths scrubbed). No real sleep: the sleeper is a spy.
RSpec.describe Samagotchi::CodexRollout do
  let(:fixture) { File.expand_path("fixtures/codex_rollout/session_meta_tui.jsonl", __dir__) }
  let(:tui_line) { File.read(fixture) }
  let(:thread) { JSON.parse(tui_line).dig("payload", "id") }
  let(:root) { File.realpath(Dir.mktmpdir("rollout")) }
  let(:codex_home) { File.join(root, "codex") }
  let(:day) { File.join(codex_home, "sessions", "2026", "11", "29").tap { |d| FileUtils.mkdir_p(d) } }
  let(:path) { File.join(day, "rollout-2026-11-29T18-32-39-#{thread}.jsonl") }
  let(:sleeps) { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }

  after { FileUtils.remove_entry(root) }

  def check(at = path, session: thread, home: codex_home) = described_class.interactive_start?(at, session: session, codex_home: home,
                                                                                                   sleeper: sleeper)

  def meta_line(**payload)
    data = JSON.parse(tui_line)
    data["payload"].merge!(payload.transform_keys(&:to_s))
    "#{JSON.generate(data)}\n"
  end

  it "passes a real interactive Codex's line 1 (about 19 KB), with more lines after it, at once" do
    expect(tui_line.bytesize).to be > 18_000
    File.write(path, "#{tui_line}{\"type\":\"event_msg\"}\n")

    expect(check).to be(true)
    expect(sleeps).to eq([])
  end

  it "passes a line 1 whose base_instructions is over 64 KB; one over 1 MiB fails closed" do
    File.write(path, meta_line(base_instructions: { "text" => "x" * 70_000 }))
    expect(check).to be(true)

    File.write(path, meta_line(base_instructions: { "text" => "x" * (described_class::LINE_MAX_BYTES + 10) }))
    expect(check).to be(false)
    expect(sleeps).to eq([])
  end

  it "fails a codex exec, another thread_source, a non-string source, another id, or another record type" do
    File.write(path, meta_line(originator: "codex_exec"))
    expect(check).to be(false)
    File.write(path, meta_line(thread_source: "subagent"))
    expect(check).to be(false)
    File.write(path, meta_line(source: { "subagent" => "x" }))
    expect(check).to be(false)
    File.write(path, meta_line(id: "01a2285d-0000-7000-8000-000000000000"))
    expect(check).to be(false)
    File.write(path, tui_line.sub('"type":"session_meta"', '"type":"response_item"'))
    expect(check).to be(false)
    File.write(path, "not json\n")
    expect(check).to be(false)
  end

  it "fails a symlink (even into the sessions folder), a path outside <codex home>/sessions, and an unreadable file" do
    real = File.join(day, "real.jsonl")
    File.write(real, tui_line)
    File.symlink(real, path)
    expect(check).to be(false)

    outside = File.join(root, "rollout-#{thread}.jsonl")
    File.write(outside, tui_line)
    expect(check(outside)).to be(false)
    expect(check(path, home: File.join(root, "other"))).to be(false)

    File.delete(path)
    File.write(path, tui_line)
    File.chmod(0o000, path)
    expect(check).to be(false) unless Process.uid.zero?
    expect(sleeps).to eq([])
  end

  it "fails a FIFO at the path without blocking, and a FIFO swapped in after the lstat (the open file's own stat)" do
    File.mkfifo(path)
    expect(check).to be(false)

    File.delete(path)
    File.write(path, tui_line)
    swapped = false
    allow(File).to receive(:lstat).and_wrap_original do |original, at|
      original.call(at).tap do
        next if swapped || at != path

        swapped = true
        File.delete(at)
        File.mkfifo(at)
      end
    end
    expect(check).to be(false)
    expect(swapped).to be(true)
    expect(sleeps).to eq([])
  end

  it "follows a codex home that is itself a link (a dotfiles one): the real paths are compared" do
    File.write(path, tui_line)
    link = File.join(root, "codex-link")
    File.symlink(codex_home, link)

    expect(check(File.join(link, "sessions", "2026", "11", "29", File.basename(path)), home: link)).to be(true)
  end

  it "tries a missing file, a 0-byte one and a partial line TRIES times, then gives up (no real sleep)" do
    expect(check).to be(false)
    expect(sleeps).to eq([described_class::TRY_SECONDS] * (described_class::TRIES - 1))

    sleeps.clear
    File.write(path, "")
    expect(check).to be(false)
    expect(sleeps.size).to eq(described_class::TRIES - 1)

    sleeps.clear
    File.write(path, tui_line.chomp[0, 9000])
    expect(check).to be(false)
    expect(sleeps.size).to eq(described_class::TRIES - 1)
  end

  it "passes a partial line completed by the third try" do
    File.write(path, tui_line[0, 5000])
    writer = lambda do |seconds|
      sleeps << seconds
      File.write(path, tui_line) if sleeps.size == 2
    end

    expect(described_class.interactive_start?(path, session: thread, codex_home: codex_home, sleeper: writer)).to be(true)
    expect(sleeps.size).to eq(2)
  end

  it "fails a path that isn't absolute, or no session" do
    File.write(path, tui_line)
    expect(check("rollout.jsonl")).to be(false)
    expect(check(nil)).to be(false)
    expect(check(session: nil)).to be(false)
  end
end
