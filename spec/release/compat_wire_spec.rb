# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require_relative "../../script/release/compat_wire"
require_relative "../../script/release/compat_remote"
require_relative "../../script/release/release_tools"

# The wire samples' recorder (script/release/compat_wire.rb): what it pins and
# the determinism guard release:bump runs (ReleaseTools.write_compat_wire!).
# What the samples say is read by spec/compat/wire_readers_spec.rb.
RSpec.describe CompatWire do
  let(:tmp) { Dir.mktmpdir("compat-wire-") }

  after { FileUtils.rm_rf(tmp) }

  def read(dir, name) = JSON.parse(File.read(File.join(dir, name)))

  describe ".normalise" do
    it "pins times, event ids' epochs, measured numbers, the temp folder, chi's version and the system prompt" do
      raw = { status: 200, "body" => { event_id: "41-9a8b7c6d", at: "2026-11-11T10:20:30.123+01:00", gen_ms: 37,
                                       count: 3, chi_version: Samagotchi::VERSION, path: "/tmp/rec-x/README.md",
                                       messages: [{ role: "system", content: "You are Chi, today" },
                                                  { role: "system", content: "[SYSTEM: REMINDERS DUE]" }] } }

      shown = described_class.normalise(raw, version: "1.2.3", roots: ["/tmp/rec-x"])

      expect(shown).to eq("body" => { "at" => "2026-01-01T00:00:00Z", "chi_version" => "1.2.3", "count" => 3,
                                      "event_id" => "41-0c0ffee0", "gen_ms" => 1000,
                                      "messages" => [{ "content" => "<system prompt>", "role" => "system" },
                                                     { "content" => "[SYSTEM: REMINDERS DUE]", "role" => "system" }],
                                      "path" => "/compat-fixture/README.md" },
                          "status" => 200)
      expect(shown.keys).to eq(shown.keys.sort)
    end

    it "pins the checkout the recording runs from (a prompt part's AGENTS.md), as given and as its realpath" do
      root = File.expand_path("../..", __dir__)
      raw = { "params" => { "path" => File.join(root, "AGENTS.md") }, "ref" => File.join(File.realpath(root), "AGENTS.md") }

      expect(described_class.normalise(raw, version: "1.2.3"))
        .to eq("params" => { "path" => "/compat-project/AGENTS.md" }, "ref" => "/compat-project/AGENTS.md")
    end

    it "pins last_turn.seconds only, not another seconds key" do
      raw = { "body" => { "last_turn" => { "seconds" => 0.1, "steps" => 2 }, "seconds" => 7, "recap" => { "seconds" => 5 } } }

      shown = described_class.normalise(raw, version: "1.2.3")

      expect(shown["body"]["last_turn"]).to eq("seconds" => 1000, "steps" => 2)
      expect(shown["body"]).to include("seconds" => 7, "recap" => { "seconds" => 5 })
    end

    it "is idempotent on a recording" do
      described_class.record!(tmp, version: "1.2.3")

      described_class::FILES.each do |name|
        recorded = described_class.read_sample(File.join(tmp, name))
        expect(described_class.normalise(recorded, version: "1.2.3")).to eq(recorded), name
      end
    end
  end

  describe ".with_isolated_env" do
    # The worker writes inline; record! splits the normalized session sample.
    it "pins session.split_messages off for the block, and puts it back" do
      seen = :unset
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") do
        described_class.with_isolated_env(tmp) { seen = ENV.fetch("SAMAGOTCHI_SESSION_SPLIT_MESSAGES", nil) }
        expect([seen, ENV.fetch("SAMAGOTCHI_SESSION_SPLIT_MESSAGES", nil)]).to eq(%w[false 1])
      end
    end
  end

  # The log is the process's, shared with threads of earlier examples: one
  # left open in the temp home makes that folder again under its removal.
  describe ".without_log_file" do
    it "keeps the process's log out of the recording's homes, during the block and after it" do
      own = Samagotchi::Log.path
      inside = :unset
      described_class.with_isolated_env(tmp) do
        Samagotchi::Log.warn(:worker, "compat_recording")
        inside = Samagotchi::Log.path
      end
      Samagotchi::Log.warn(:worker, "late_record")

      expect([inside, Samagotchi::Log.path, File.exist?(File.join(tmp, "state"))]).to eq([nil, own, false])
      expect(File.read(own)).to include("late_record")
      expect(File.read(own)).not_to include("compat_recording")
    end
  end

  describe ".record!" do
    it "names no path of the recording's machine in any sample" do
      described_class.record!(tmp, version: "1.2.3")

      expect(described_class.machine_path(tmp, described_class::FILES)).to be_nil
    end

    it "writes the normalized session messages as a deterministic split sample" do
      other = Dir.mktmpdir("compat-wire-second-")
      described_class.record!(tmp, version: "1.2.3")
      described_class.record!(other, version: "1.2.3")

      expect(File.binread(File.join(tmp, described_class::SESSION_LOG)))
        .to eq(File.binread(File.join(other, described_class::SESSION_LOG)))
      session = read(tmp, described_class::SESSION_FILE)
      expect(session).to have_key("messages_log")
      expect(session).not_to have_key("messages")
    ensure
      FileUtils.rm_rf(other) if other
    end
  end

  describe ".first_difference" do
    it "names the first JSON path where two values differ, nil when equal" do
      a = { "body" => { "items" => [{ "at" => 1 }, { "at" => 2 }] } }

      expect(described_class.first_difference(a, JSON.parse(JSON.generate(a)))).to be_nil
      expect(described_class.first_difference(a, { "body" => { "items" => [{ "at" => 1 }, { "at" => 3 }] } }))
        .to eq("$.body.items[1].at")
      expect(described_class.first_difference(a, { "body" => { "items" => [{ "at" => 1 }] } })).to eq("$.body.items[1]")
      expect(described_class.first_difference(a, { "body" => nil })).to eq("$.body")
    end
  end

  describe "ReleaseTools.write_compat_wire!" do
    it "writes the recording into wire/ when two recordings agree" do
      paths = ReleaseTools.send(:write_compat_wire!, tmp, "1.2.3")

      expect(paths).to eq((described_class::FILES + CompatRemote::FILES).map { |name| File.join(tmp, "wire", name) })
      expect(read(File.join(tmp, "wire"), "remote/resolve_head.json")).to include("status" => 200, "reply" => include("via" => "head"))
      expect(read(File.join(tmp, "wire"), "state.json")).to include("route" => "state", "status" => 200)
      events = read(File.join(tmp, "wire"), described_class::EVENTS_FILE)
      expect(events.first).to include("type" => "turn_started")
      expect(events.map { |event| event.fetch("type") }).to include("tool_call_started", "tool_call_completed", "hook_notice", "turn_completed")
      expect(events.find { |event| event["type"] == "generation_chunk" }.fetch("data")).to include("text" => "Reading.")
      expect(events).to all(satisfy { |event| event.dig("data", "type") == event.fetch("type") })
    end

    it "refuses a field the normaliser leaves unpinned, naming its file and path" do
      recordings = 0
      allow(described_class).to receive(:record!).and_wrap_original do |original, dir, **options|
        original.call(dir, **options).tap do
          recordings += 1
          path = File.join(dir, "tail.json")
          data = read(dir, "tail.json")
          data["body"]["session_id"] = "random-#{recordings}"
          File.write(path, JSON.generate(data))
        end
      end

      expect { ReleaseTools.send(:write_compat_wire!, tmp, "1.2.3") }
        .to raise_error(ReleaseTools::Error, %r{wire/tail\.json differ at \$\.body\.session_id: pin it in CompatWire\.normalise})
      expect(File).not_to exist(File.join(tmp, "wire"))
    end

    it "refuses a remote sample that differs between recordings" do
      recordings = 0
      allow(CompatRemote).to receive(:record!).and_wrap_original do |original, dir, **options|
        original.call(dir, **options).tap do
          recordings += 1
          path = File.join(dir, "remote", "info.json")
          File.write(path, JSON.generate(read(dir, "remote/info.json").merge("pid" => recordings)))
        end
      end
      expect { ReleaseTools.send(:write_compat_wire!, tmp, "1.2.3") }
        .to raise_error(ReleaseTools::Error, %r{wire/remote/info\.json differ at \$\.pid: pin it in CompatRemote\.pin})
      expect(File).not_to exist(File.join(tmp, "wire"))
    end
  end
end

# The remote samples' recorder (script/release/compat_remote.rb); what they
# say is read by spec/compat/remote_readers_spec.rb.
RSpec.describe CompatRemote do
  let(:tmp) { Dir.mktmpdir("compat-remote-") }

  after { FileUtils.rm_rf(tmp) }

  def read(name) = JSON.parse(File.read(File.join(tmp, "remote", "#{name}.json")))

  it "records one exchange per call, chi web's process facts and the temp folder pinned, idempotent under normalise" do
    paths = described_class.record!(tmp, version: "1.2.3")

    expect(paths).to eq(described_class::FILES.map { |name| File.join(tmp, name) })
    info = read("info")
    expect(info).to include("method" => "GET", "path" => "/api/info", "query" => {}, "request" => nil, "status" => 200)
    expect(info["reply"]).to include("pid" => CompatWire::FIXED_NUMBER, "cwd" => CompatWire::CWD, "start_dir" => CompatWire::CWD,
                                     "version" => "1.2.3")
    expect(read("busy")).to include("request" => { "busy" => true, "queue" => false }, "status" => 409)
    described_class::CALLS.each do |name|
      expect(CompatWire.normalise(read(name), version: "1.2.3")).to eq(read(name)), name
    end
  end

  it "refuses a sample that names the recording's machine (the home folder, a /private realpath)" do
    allow(described_class).to receive(:pin).and_wrap_original do |original, name, exchange, **options|
      shown = original.call(name, exchange, **options)
      name == "show" ? shown.merge("reply" => { "cwd" => File.join(Dir.home, "x") }) : shown
    end
    expect { described_class.record!(tmp, version: "1.2.3") }
      .to raise_error(CompatRemote::Error, %r{remote/show\.json names the recording's machine \(#{Regexp.escape(Dir.home)}\)})

    File.write(File.join(tmp, "remote", "show.json"), JSON.generate("cwd" => "/private/var/folders/x"))
    expect(CompatWire.machine_path(tmp, described_class::FILES)).to eq(["remote/show.json", "/private/"])
  end

  it "leaves SessionManager's start methods as they were after a recording: a stub's arguments are still checked" do
    described_class.load_chi
    manager = Samagotchi::SessionManager
    before = described_class::SpawnGuard::METHODS.to_h { |name| [name, manager.method(name).owner] }

    described_class.record!(tmp, version: "1.2.3")

    expect(described_class::SpawnGuard::METHODS.to_h { |name| [name, manager.method(name).owner] }).to eq(before)
    expect { allow(manager).to receive(:resume_session).with("x", bogus: 1) }.to raise_error(RSpec::Mocks::MockExpectationError, /bogus/)
  end

  it "refuses a recording in which chi web starts a worker" do
    described_class.load_chi
    allow(Samagotchi::Web::App).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |app|
        allow(app).to receive(:handle_resolve).and_wrap_original do |handler, *args|
          Samagotchi::SessionManager.resume_session(CompatRemote::ID)
          handler.call(*args)
        end
      end
    end

    expect { described_class.record!(tmp, version: "1.2.3") }
      .to raise_error(CompatRemote::Error, /chi web started a worker \(resume_session\)/)
  end
end
