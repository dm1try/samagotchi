# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

require "samagotchi/web/session_hub"
require "support/session_hubs"
require "samagotchi/schedules"
require "samagotchi/atomic_file"
require "samagotchi/pages"
require "samagotchi/session"
require "samagotchi/session_continue"
require "samagotchi/owner_lock"
require "samagotchi/bridge/now_line"

# The hub keeps chi web's one projection of the session list, fed by a scan
# over the state dir, and tells its subscribers what changed. Files stay
# the source of truth; the specs drive #scan by hand, as a tick would.
RSpec.describe Samagotchi::Web::SessionHub do
  let(:root) { Dir.mktmpdir("session-hub-spec") }
  let(:state_dir) { File.join(root, "sessions") }
  # What is installed, as InstalledVersions#newest says (nil: no `chi` event).
  let(:installed) { Struct.new(:newest).new(nil) }
  let(:hub) { described_class.new(state_dir: state_dir, installed_versions: installed) }
  let(:events) { [] }

  before { hub.subscribe(->(event) { events << event }) }

  after do
    stop_session_hubs
    FileUtils.rm_rf(root)
  end

  def save_session(prompt: "hi", working_directory: "/tmp/proj", project_root: :from_dir, status: "idle")
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: working_directory).tap do |s|
      s.last_prompt = prompt
      s.status = status
      s.project_root = project_root unless project_root == :from_dir
      s.save(state_dir: state_dir)
    end
  end

  # Session#save stamps updated_at with now (and two sessions made in the
  # same millisecond share a created_at); the file is edited to say otherwise.
  def backdate(session, time)
    path = File.join(state_dir, "#{session.id}.json")
    data = JSON.parse(File.read(path))
    data["updated_at"] = data["created_at"] = time.iso8601(3)
    File.write("#{path}.tmp", JSON.generate(data))
    File.rename("#{path}.tmp", path)
  end

  def session_dir(session)
    Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
  end

  def types
    events.map(&:type)
  end

  describe "#scan" do
    it "can seed the projection without launching a schedule tick" do
      allow(hub).to receive(:schedule_tick)

      hub.scan(tick: false)

      expect(hub).not_to have_received(:schedule_tick)
    end

    it "runs at most one retention sweep outside the projection lock" do
      entered = Queue.new
      release = Queue.new
      manager = double("manager", session_owner: nil)
      allow(manager).to receive(:retention_sweep_if_due) { entered << true; release.pop }
      local_hub = described_class.new(state_dir: state_dir, manager: manager, installed_versions: installed)
      session = save_session

      scanner = Thread.new { local_hub.scan }
      expect(entered.pop(timeout: 2)).to be(true)
      expect(scanner.join(2)).not_to be_nil
      expect(local_hub.snapshot.map { |s| s[:id] }).to include(session.id)
      local_hub.touch(session.id)
      local_hub.sweep_if_due
      expect(manager).to have_received(:retention_sweep_if_due).once
    ensure
      release << true if release
      join!(scanner, "retention scan") if scanner
      local_hub&.stop
    end

    # The sweep writes into the state dir: whoever stops the hub can then
    # remove that dir (chi web at exit, a spec's teardown).
    it "stops only once a running sweep has ended, and starts none after" do
      entered = Queue.new
      release = Queue.new
      swept = []
      manager = double("manager", session_owner: nil)
      allow(manager).to receive(:retention_sweep_if_due) do
        entered << true
        release.pop
        swept << :done
      end
      local_hub = described_class.new(state_dir: state_dir, manager: manager, installed_versions: installed)

      local_hub.sweep_if_due
      expect(entered.pop(timeout: 2)).to be(true)
      stopper = Thread.new { local_hub.stop }
      expect(stopper.join(0.2)).to be_nil
      release << true
      join!(stopper, "the hub's stop")
      expect(swept).to eq([:done])
      local_hub.sweep_if_due
      expect(manager).to have_received(:retention_sweep_if_due).once
    ensure
      release << true if release
      join!(stopper, "the hub's stop") if stopper
    end

    it "builds the projection from the files on the first scan and tells subscribers of each session" do
      a = save_session(prompt: "first")
      b = save_session(prompt: "second")

      hub.scan

      expect(hub.snapshot.map { |s| s[:id] }).to contain_exactly(a.id, b.id)
      expect(types).to eq(%w[session session])
      expect(events.map { |e| e.data[:session][:last_prompt] }).to contain_exactly("first", "second")
      expect(events.map(&:seq)).to eq([1, 2])
    end

    describe "a continue that crashed after it archived its session" do
      let(:clock) { [100.0] }
      let(:hub) { described_class.new(state_dir: state_dir, installed_versions: installed, now: -> { clock[0] }) }
      let(:session) { save_session }
      let(:intent_path) { File.join(session_dir(session), Samagotchi::SessionContinue::CONTINUE_INTENT) }

      def crash_continue
        Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
        File.write(intent_path, JSON.generate(successor_id: SecureRandom.uuid))
      end

      def scan_after(seconds)
        clock[0] += seconds
        hub.scan
      end

      def shown_archived = hub.summary(session.id)[:archived]

      it "is repaired by the first scan, before the session is published" do
        crash_continue

        hub.scan

        expect(events.map { |e| e.data[:session][:archived] }).to eq([false])
        expect(File.exist?(intent_path)).to be(false)
      end

      it "is left by a plain scan and repaired by the next full one, the session shown again" do
        session
        hub.scan
        crash_continue

        scan_after(1)
        expect([shown_archived, File.exist?(intent_path)]).to eq([true, true])
        scan_after(described_class::FULL_PROBE_INTERVAL - 1)
        expect([shown_archived, File.exist?(intent_path)]).to eq([false, false])
        expect(events.last.data[:session]).to include(id: session.id, archived: false)
      end

      it "is looked for only by the first scan and each full one" do
        allow(Samagotchi::SessionContinue).to receive(:repair_interrupted)

        hub.scan
        9.times { scan_after(1) }
        expect(Samagotchi::SessionContinue).to have_received(:repair_interrupted).once
        scan_after(1)
        expect(Samagotchi::SessionContinue).to have_received(:repair_interrupted).with(state_dir: state_dir).twice
      end
    end

    it "never shows a chi scratch session" do
      shown = save_session(prompt: "kept")
      scratch = save_session(prompt: "throwaway").tap { |s| s.scratch = true }.save(state_dir: state_dir)

      hub.scan

      expect(hub.snapshot.map { |s| s[:id] }).to eq([shown.id])
      expect(events.map { |e| e.data[:session][:id] }).not_to include(scratch.id)
    end

    it "emits one session event for a new file, and nothing for a tick with no change" do
      hub.scan
      a = save_session
      hub.scan
      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(id: a.id, owner: nil, bridge_up: false, status: "idle")
    end

    it "emits the new last_prompt and updated_at when a session file changes" do
      a = save_session(prompt: "before")
      hub.scan
      events.clear
      a.last_prompt = "after"
      a.updated_at = (Time.now + 5).iso8601(3)
      a.save(state_dir: state_dir)

      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(last_prompt: "after", updated_at: a.updated_at)
      expect(hub.snapshot.first[:last_prompt]).to eq("after")
    end

    it "emits a session event when a question opens and when it closes" do
      manager = double("manager", session_owner: Samagotchi::OwnerLock::Owner.new(kind: "worker", pid: 1), retention_sweep_if_due: nil)
      hub = described_class.new(state_dir: state_dir, manager: manager)
      hub.subscribe(->(event) { events << event })
      a = save_session
      FileUtils.mkdir_p(session_dir(a))
      File.write(File.join(session_dir(a), "bridge.json"), JSON.generate(port: 4321, pid: 1))
      hub.scan
      events.clear

      a.pending_question = { id: "q1", question: "Which?" }
      a.save(state_dir: state_dir)
      hub.scan
      a.pending_question = nil
      a.save(state_dir: state_dir)
      hub.scan

      expect(events.map { |e| e.data[:session][:pending_question] }).to eq([{ id: "q1", kind: "question" }, nil])
    end

    it "clears an answered question in the projection without waiting for a scan" do
      manager = double("manager", session_owner: Samagotchi::OwnerLock::Owner.new(kind: "worker", pid: 1),
                                  retention_sweep_if_due: nil)
      hub = described_class.new(state_dir: state_dir, manager: manager)
      hub.subscribe(->(event) { events << event })
      a = save_session
      FileUtils.mkdir_p(session_dir(a))
      File.write(File.join(session_dir(a), "bridge.json"), JSON.generate(port: 4321, pid: 1))
      a.pending_question = { id: "q1", question: "Which?" }
      a.save(state_dir: state_dir)
      hub.scan
      events.clear

      expect(hub.snapshot.first[:now]).to include(phase: "waiting", text: "Which?")
      hub.resolve_question(a.id, question_id: "q1")

      expect(events.map { |event| event.data[:session][:pending_question] }).to eq([nil])
      expect(hub.snapshot.first[:pending_question]).to be_nil
      # Its now line stops saying it waits: nothing between turns.
      expect(hub.snapshot.first[:now]).to be_nil
    end

    it "puts an answered question's running session back to working in the projection" do
      manager = double("manager", session_owner: Samagotchi::OwnerLock::Owner.new(kind: "worker", pid: 1),
                                  retention_sweep_if_due: nil)
      hub = described_class.new(state_dir: state_dir, manager: manager)
      a = save_session(status: "running")
      FileUtils.mkdir_p(session_dir(a))
      File.write(File.join(session_dir(a), "bridge.json"), JSON.generate(port: 4321, pid: 1))
      a.pending_question = { id: "q1", question: "Which?" }
      a.save(state_dir: state_dir)
      hub.scan
      expect(hub.snapshot.first[:now]).to include(phase: "waiting")

      hub.resolve_question(a.id, question_id: "q1")
      expect(hub.snapshot.first[:now]).to eq(phase: "running", text: nil, tool: nil, at: nil)
    end

    it "updates worker compatibility when a newer chi is installed" do
      a = save_session
      lock = Samagotchi::OwnerLock.acquire(session_dir(a), kind: "worker", wait: 0)
      File.write(File.join(session_dir(a), "bridge.json"),
                 JSON.generate(port: 4321, version: Samagotchi::VERSION, features: ["restart"]))
      hub.scan
      expect(hub.snapshot.first[:worker_compat]).to eq("ok")
      events.clear

      installed.newest = "99.0.0"
      hub.refresh_installed

      expect(types).to eq(%w[chi session])
      expect(hub.snapshot.first[:worker_compat]).to eq("restart_suggested")
      expect(events.last.data[:session]).to include(worker_version: Samagotchi::VERSION, worker_compat: "restart_suggested")
    ensure
      lock&.release
    end

    it "reports no question from a file whose worker is gone (it died waiting; nobody can answer it)" do
      a = save_session(status: "running")
      a.pending_question = { id: "q1", question: "Which?" }
      a.save(state_dir: state_dir)

      hub.scan

      expect(events.first.data[:session]).to include(id: a.id, owner: nil, pending_question: nil)
      expect(hub.snapshot.first[:pending_question]).to be_nil
    end

    it "emits session_gone for a deleted file and drops it from the projection" do
      a = save_session
      hub.scan
      events.clear
      File.delete(File.join(state_dir, "#{a.id}.json"))

      hub.scan

      expect(types).to eq(%w[session_gone])
      expect(events.first.data).to eq(id: a.id)
      expect(hub.snapshot).to eq([])
    end

    it "leaves a corrupt file out, as Session.list does" do
      a = save_session
      File.write(File.join(state_dir, "corrupt.json"), "{ invalid")

      hub.scan

      expect(hub.snapshot.map { |s| s[:id] }).to eq([a.id])
      expect(types).to eq(%w[session])
    end

    it "emits the recap preview once recap.json is written into the session's folder" do
      a = save_session
      hub.scan
      events.clear
      FileUtils.mkdir_p(session_dir(a))
      File.write(File.join(session_dir(a), "recap.json"), JSON.generate(text: "We fixed the login. Then the tests.", covered: 2))

      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(id: a.id, recap: "We fixed the login.")
    end

    it "keeps an archived session, marked archived, once the marker is written (the page filters it)" do
      a = save_session
      FileUtils.mkdir_p(session_dir(a))
      hub.scan
      expect(events.first.data[:session]).to include(archived: false)
      events.clear

      Samagotchi::ArchiveStore.archive(a.id, state_dir: state_dir)
      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(id: a.id, archived: true)
      expect(hub.snapshot.map { |s| s[:id] }).to eq([a.id])
    end

    it "emits a session stopped when its stop marker is written, the session file untouched, and idle again when it goes" do
      a = save_session
      FileUtils.mkdir_p(session_dir(a))
      hub.scan
      events.clear

      Samagotchi::Session.mark_stopped(a.id, state_dir: state_dir)
      hub.scan
      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(id: a.id, status: "stopped")
      events.clear

      Samagotchi::Session.clear_stopped(a.id, state_dir: state_dir)
      hub.scan
      expect(events.map { |e| e.data[:session][:status] }).to eq(["idle"])
    end

    it "is an empty projection without a state dir, and fills in when the dir appears" do
      hub.scan

      expect(hub.snapshot).to eq([])
      expect(events).to eq([])

      a = save_session
      hub.scan

      expect(hub.snapshot.map { |s| s[:id] }).to eq([a.id])
    end

    it "keeps delivering to the other subscribers when one raises" do
      hub.subscribe(->(_event) { raise "boom" })
      seen = []
      hub.subscribe(->(event) { seen << event.type })
      save_session

      expect { hub.scan }.not_to raise_error
      expect(seen).to eq(%w[session])
      expect(types).to eq(%w[session])
    end

    it "stops delivering to a subscriber that unsubscribed" do
      seen = []
      handle = hub.subscribe(->(event) { seen << event.type })
      save_session
      hub.scan
      handle.unsubscribe
      save_session
      hub.scan

      expect(seen).to eq(%w[session])
      expect(types).to eq(%w[session session])
    end
  end

  describe "the pages folder (the `pages` event)" do
    let(:pages_dir) { File.join(root, "pages") }
    let(:hub) { described_class.new(state_dir: state_dir, installed_versions: installed, pages_dir: pages_dir) }

    # A folder's mtime moved past what the last scan saw, whatever the
    # file system's clock resolution.
    def bump(dir)
      File.utime(Time.now + 5, Time.now + 5, dir)
    end

    it "says nothing on the first look, with or without the folder" do
      FileUtils.mkdir_p(pages_dir)
      hub.scan(tick: false)
      expect(types).to eq([])

      bare = described_class.new(state_dir: state_dir, installed_versions: installed, pages_dir: File.join(root, "none"))
      seen = []
      bare.subscribe(->(event) { seen << event.type })
      bare.scan(tick: false)
      expect(seen).to eq([])
    end

    it "emits pages once when the folder appears (the first page), and again when a script is added or removed" do
      hub.scan(tick: false)
      FileUtils.mkdir_p(pages_dir)
      File.write(File.join(pages_dir, "usage.rb"), "x")
      hub.scan(tick: false)
      expect(types).to eq(%w[pages])
      expect(events.last.data).to eq({})

      hub.scan(tick: false)
      expect(types).to eq(%w[pages]) # nothing changed

      File.write(File.join(pages_dir, "other.rb"), "x")
      bump(pages_dir)
      hub.scan(tick: false)
      expect(types).to eq(%w[pages pages])

      FileUtils.rm_rf(pages_dir)
      hub.scan(tick: false)
      expect(types).to eq(%w[pages pages pages])
    end

    describe "the runs' results (each page's output.json under the state dir)" do
      let(:results_dir) { File.join(root, "results") }
      let(:hub) do
        described_class.new(state_dir: state_dir, installed_versions: installed, pages_dir: pages_dir, page_results_dir: results_dir)
      end

      # As Pages::Store.write: a new file renamed in, with the same text and
      # length unless told otherwise.
      def store_result(name, text = "{}")
        dir = File.join(results_dir, name)
        FileUtils.mkdir_p(dir)
        Samagotchi::AtomicFile.write(File.join(dir, "output.json"), text)
      end

      it "says nothing on the first look, then once for each result written" do
        store_result("usage")
        hub.scan(tick: false)
        expect(types).to eq([])

        store_result("usage")
        hub.scan(tick: false)
        expect(types).to eq(%w[pages])
        expect(events.last.data).to eq({})

        hub.scan(tick: false)
        expect(types).to eq(%w[pages]) # nothing written since

        store_result("usage", '{"error": {"message": "boom"}}')
        store_result("other")
        hub.scan(tick: false)
        expect(types).to eq(%w[pages pages]) # two results in one tick are one event
      end

      it "emits when the first page ever runs (no results folder before) and when a result goes" do
        hub.scan(tick: false)
        store_result("usage")
        hub.scan(tick: false)
        expect(types).to eq(%w[pages])

        FileUtils.rm_rf(File.join(results_dir, "usage"))
        hub.scan(tick: false)
        expect(types).to eq(%w[pages pages])
      end

      it "emits once for a script and a result changed in the same tick" do
        hub.scan(tick: false)
        FileUtils.mkdir_p(pages_dir)
        store_result("usage")
        hub.scan(tick: false)
        expect(types).to eq(%w[pages])
      end

      it "says nothing for a lock file, a page folder with no result, or a write still under its temporary name" do
        hub.scan(tick: false)
        FileUtils.mkdir_p(File.join(results_dir, "usage"))
        FileUtils.touch(File.join(results_dir, "usage.lock"))
        File.write(File.join(results_dir, "usage", "output.json.1.0a0b0c0d.tmp"), "{")
        hub.scan(tick: false)
        expect(types).to eq([])
      end

      it "sees what Pages::Store writes, a good run and a failure" do
        stub_const("ENV", ENV.to_h.merge("XDG_STATE_HOME" => File.join(root, "xdg"), "XDG_CONFIG_HOME" => File.join(root, "cfg")))
        real = described_class.new(state_dir: state_dir, installed_versions: installed, page_results_dir: Samagotchi::Pages.state_dir)
        seen = []
        real.subscribe(->(event) { seen << event.type })
        real.scan(tick: false)
        Samagotchi::Pages::Store.record_run("usage", title: "U", blocks: [], duration_ms: 1, script_sha: "x")
        real.scan(tick: false)
        expect(seen).to eq(%w[pages])
        Samagotchi::Pages::Store.record_failure("usage", message: "boom", line: 1, script_sha: "x")
        real.scan(tick: false)
        expect(seen).to eq(%w[pages pages])
      end
    end

    it "watches nothing without a folder to watch (the default)" do
      plain = described_class.new(state_dir: state_dir, installed_versions: installed)
      seen = []
      plain.subscribe(->(event) { seen << event.type })
      plain.scan(tick: false)
      FileUtils.mkdir_p(pages_dir)
      plain.scan(tick: false)
      expect(seen).to eq([])
    end
  end

  describe "#touch" do
    it "rescans one session right away and emits its change without a tick" do
      a = save_session(prompt: "before")
      hub.scan
      events.clear
      a.last_prompt = "after"
      a.save(state_dir: state_dir)

      hub.touch(a.id)

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(id: a.id, last_prompt: "after")
    end

    it "emits session_gone for a session whose file went, and nothing for an id it never knew" do
      a = save_session
      hub.scan
      events.clear
      File.delete(File.join(state_dir, "#{a.id}.json"))

      hub.touch(a.id)
      hub.touch("never-seen")

      expect(types).to eq(%w[session_gone])
    end

    it "picks up a session the tick hasn't seen yet (the page's own create)" do
      hub.scan
      a = save_session

      hub.touch(a.id)

      expect(types).to eq(%w[session])
      expect(hub.snapshot.map { |s| s[:id] }).to eq([a.id])
    end
  end

  describe "#working_directory" do
    it "is a scanned session's folder, from the projection: nil for one it hasn't seen" do
      session = save_session(working_directory: "/tmp/proj-a")
      expect(hub.working_directory(session.id)).to be_nil

      hub.scan

      expect(hub.working_directory(session.id)).to eq("/tmp/proj-a")
      expect(hub.working_directory("0123456789abcdef")).to be_nil
    end
  end

  describe "#snapshot" do
    it "sorts by updated_at desc like Session.list, and takes sort and order" do
      old = save_session(prompt: "old")
      new = save_session(prompt: "new")
      backdate(old, Time.now - 60)
      hub.scan

      expect(hub.snapshot.map { |s| s[:last_prompt] }).to eq(%w[new old])
      expect(hub.snapshot(sort: "updated_at", order: "asc").map { |s| s[:last_prompt] }).to eq(%w[old new])
      expect(hub.snapshot(sort: "created_at", order: "asc").map { |s| s[:id] }).to eq([old.id, new.id])
    end

    it "filters by project root, taking an old session's project from its working directory, and no filter for a nil root" do
      mine = save_session(project_root: "/repo/mine")
      other = save_session(project_root: "/repo/other")
      old = save_session(working_directory: git_repo, project_root: nil)
      hub.scan

      expect(hub.snapshot(project_root: "/repo/mine").map { |s| s[:id] }).to eq([mine.id])
      expect(hub.snapshot(project_root: old.project_root).map { |s| s[:id] }).to eq([old.id])
      expect(hub.snapshot.map { |s| s[:id] }).to contain_exactly(mine.id, other.id, old.id)
    end

    it "is the same list Session.list gives, in the same order" do
      3.times { |i| save_session(prompt: "p#{i}") }
      hub.scan

      expect(hub.snapshot.map { |s| s[:id] }).to eq(Samagotchi::Session.list(state_dir: state_dir).map(&:id))
    end
  end

  describe "#entries" do
    it "is #snapshot's summaries, each with the session it was built from (what the summary leaves out: driver, first turn)" do
      a = save_session(prompt: "one", project_root: "/tmp/proj")
      b = save_session(prompt: "two", project_root: "/tmp/other")
      b.driver = "agent:claude"
      b.save(state_dir: state_dir)
      backdate(a, Time.now - 60)
      hub.scan

      expect(hub.entries.map { |summary, session| [summary[:id], session.id, session.driver] })
        .to eq([[b.id, b.id, "agent:claude"], [a.id, a.id, nil]])
      expect(hub.entries.map(&:first)).to eq(hub.snapshot)
      expect(hub.entries(project_root: "/tmp/proj").map { |summary, _| summary[:id] }).to eq([a.id])
    end
  end

  describe "liveness" do
    let(:clock) { [0.0] }
    let(:hub) { described_class.new(state_dir: state_dir, now: -> { clock.first }) }

    # A full scan starts the retention sweep, whose owner probe briefly holds each
    # owner.lock shared; acquire's wait: 0 would lose to it. The owner reads stay real.
    before { allow(Samagotchi::SessionManager).to receive(:retention_sweep_if_due) }

    def lock_dir(session)
      session_dir(session)
    end

    def acquire(session, kind: "worker")
      Samagotchi::OwnerLock.acquire(lock_dir(session), kind: kind, wait: 0)
    end

    it "sees an owner take the session, then its bridge come up: two events, the page acts on the second" do
      a = save_session(status: "idle")
      hub.scan
      events.clear

      lock = acquire(a)
      hub.scan
      expect(types).to eq(%w[session])
      expect(events.last.data[:session]).to include(owner: "worker", status: "idle", bridge_up: false)

      File.write(File.join(lock_dir(a), "bridge.json"), JSON.generate(port: 4321, started_at: Time.now.iso8601(3)))
      hub.scan
      expect(types).to eq(%w[session session])
      expect(events.last.data[:session]).to include(owner: "worker", bridge_up: true)
    ensure
      lock&.release
    end

    it "emits the running turn's card with actions when pending_card.json appears, and again when it goes" do
      a = save_session(status: "running")
      lock = acquire(a)
      File.write(File.join(lock_dir(a), "bridge.json"), JSON.generate(port: 4321, started_at: Time.now.iso8601(3)))
      hub.scan
      events.clear

      Samagotchi::Bridge::PendingCard.new(lock_dir(a)).tap do |pending|
        pending.call({ type: :card, id: "check-in-1", source: "check-in", in_turn: true,
                       actions: [{ label: "Nudge", command: "/checkin nudge" }] })
        hub.scan
        expect(types).to eq(%w[session])
        expect(events.last.data[:session][:pending_card]).to eq(id: "check-in-1", bundle: "check-in")

        pending.call({ type: :turn_completed })
        hub.scan
        expect(types).to eq(%w[session session])
        expect(events.last.data[:session][:pending_card]).to be_nil
      end
    ensure
      lock&.release
    end

    it "emits the running turn's step when now.json changes, and nothing when a step says the same" do
      a = save_session(status: "running")
      lock = acquire(a)
      File.write(File.join(lock_dir(a), "bridge.json"), JSON.generate(port: 4321, started_at: Time.now.iso8601(3)))
      hub.scan
      events.clear

      clock = [Time.now]
      line = Samagotchi::Bridge::NowLine.new(lock_dir(a), clock: -> { clock.first })
      line.call({ type: :turn_started, turn_id: "t1" })
      clock[0] += 1
      line.call({ type: :tool_call_started, iteration: 1, tool: "execute", title: "rspec spec/foo_spec.rb" })
      hub.scan
      expect(types).to eq(%w[session])
      expect(events.last.data[:session][:now]).to include(phase: "running", text: "rspec spec/foo_spec.rb")

      clock[0] += 1
      line.call({ type: :tool_call_started, iteration: 2, tool: "execute", title: "rspec spec/foo_spec.rb" })
      FileUtils.touch(lock_dir(a), mtime: Time.now + 5) # the folder changed (another file of the turn)
      hub.scan
      expect(types).to eq(%w[session])
    ensure
      lock&.release
    end

    it "emits the background tasks' number once as work.json changes, and reads no work.json on a scan with no change" do
      a = save_session
      lock = acquire(a)
      hub.scan
      events.clear

      Samagotchi::AtomicFile.write(File.join(lock_dir(a), "work.json"), JSON.generate(pid: Process.pid, tasks: %w[t1 t2]))
      hub.scan
      expect(events.map { |e| e.data[:session].slice(:status, :running_tasks) }).to eq([{ status: "idle", running_tasks: 2 }])

      expect(Samagotchi::WorkMark).not_to receive(:saved)
      hub.scan
      expect(events.size).to eq(1)
    ensure
      lock&.release
    end

    describe "the tasks a gone worker left (work.json)" do
      let(:session) { save_session }
      let(:looks) { [] }
      let(:answer) { { count: 1, open: true } }

      before do
        # What each look at the tasks finds, in place of the processes.
        allow(Samagotchi::RunningNow::Tasks).to receive(:new) do |own_ids:, root:|
          looks << [own_ids.call, root.call]
          states = ([:running] * answer[:count].to_i) + (answer[:open] ? [:unknown] : [])
          jobs = states.each_with_index.map do |state, n|
            Samagotchi::RunningNow::Job.new(id: "task:t#{n}", backend: :process, actor: "model", label: "t", state: state)
          end
          instance_double(Samagotchi::RunningNow::Tasks, jobs: jobs)
        end
      end

      def write_mark(ids: %w[t1], pid: 1)
        FileUtils.mkdir_p(lock_dir(session))
        Samagotchi::AtomicFile.write(File.join(lock_dir(session), "work.json"), JSON.generate(pid: pid, tasks: ids))
      end

      def shown = hub.summary(session.id)[:running_tasks]

      def full_scan
        clock[0] += described_class::FULL_PROBE_INTERVAL
        hub.scan
      end

      it "are counted at the first scan, again every full probe while one goes on, and never after they ended" do
        write_mark
        hub.scan
        expect([shown, looks]).to eq([1, [[%w[t1], "/tmp/proj"]]])
        hub.scan
        expect(looks.size).to eq(1)
        full_scan
        expect(looks.size).to eq(2)
        events.clear

        answer.replace(count: 0, open: false)
        full_scan
        expect(events.map { |e| [e.type, e.data[:session][:running_tasks]] }).to eq([["session", nil]])
        looks.clear
        3.times { full_scan }
        # The folder changed, the file didn't: still ended.
        FileUtils.touch(lock_dir(session), mtime: Time.now + 5)
        full_scan
        expect(looks).to be_empty
        expect(shown).to be_nil
      end

      it "asks again about one chi couldn't tell about" do
        write_mark
        answer.replace(count: 0, open: true)
        hub.scan
        expect(shown).to be_nil
        answer.replace(count: 1, open: true)
        full_scan
        expect(shown).to eq(1)
      end

      it "keep their number as the worker leaves, with no event that drops it, and as the session is stopped" do
        lock = acquire(session)
        write_mark(pid: Process.pid)
        hub.scan
        expect([shown, looks]).to eq([1, []])
        events.clear

        lock.release
        hub.scan
        Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
        hub.scan
        expect(events.map { |e| e.data[:session].slice(:status, :owner, :running_tasks) })
          .to eq([{ status: "idle", owner: nil, running_tasks: 1 }, { status: "stopped", owner: nil, running_tasks: 1 }])
        expect(looks.size).to eq(1)
      ensure
        lock&.release
      end

      it "are never looked at by a touch (the page's requests), nor under the projection's lock" do
        write_mark
        hub.touch(session.id)
        expect([shown, looks]).to eq([nil, []])

        free = nil
        allow(Samagotchi::RunningNow::Tasks).to receive(:new) do
          free = !join!(Thread.new { hub.snapshot }, "a page's read").nil?
          instance_double(Samagotchi::RunningNow::Tasks, jobs: [])
        end
        hub.scan
        expect(free).to be(true)
      end

      it "drops an answer that comes after a worker took the session" do
        write_mark
        lock = nil
        allow(Samagotchi::RunningNow::Tasks).to receive(:new) do
          lock = acquire(session)
          write_mark(pid: Process.pid, ids: %w[t1 t2])
          hub.touch(session.id)
          instance_double(Samagotchi::RunningNow::Tasks, jobs: [])
        end
        hub.scan
        expect(shown).to eq(2)
      ensure
        lock&.release
      end
    end

    it "sees the owner go, on the next tick, with no file change: owner nil, bridge_up false, a 'running' shown idle" do
      a = save_session(status: "running")
      lock = acquire(a)
      File.write(File.join(lock_dir(a), "bridge.json"), JSON.generate(port: 4321))
      hub.scan
      expect(hub.snapshot.first).to include(owner: "worker", status: "running", bridge_up: true)
      events.clear

      lock.release
      hub.scan
      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(owner: nil, bridge_up: false, status: "idle")
    end

    it "treats a new worker for the same session as a change, even though owner reads worker both times" do
      a = save_session
      lock = acquire(a)
      hub.scan
      events.clear

      # The lock file holds the owner's pid; a replacement worker writes its own.
      File.write(Samagotchi::OwnerLock.path(lock_dir(a)), JSON.generate(pid: Process.pid + 100_000, kind: "worker"))
      hub.scan

      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(owner: "worker")
    ensure
      lock&.release
    end

    it "probes an unowned session only every full-probe interval: a tui on an old lock file shows up within it" do
      a = save_session
      acquire(a).release # the lock file exists from before; taking it again leaves no file signal
      hub.scan
      events.clear

      lock = acquire(a, kind: "tui")
      clock[0] += 1.0
      hub.scan
      expect(types).to eq([])

      clock[0] += described_class::FULL_PROBE_INTERVAL
      hub.scan
      expect(types).to eq(%w[session])
      expect(events.first.data[:session]).to include(owner: "tui")
    ensure
      lock&.release
    end

    it "probes in touch whatever the clock says" do
      a = save_session
      acquire(a).release
      hub.scan
      events.clear
      lock = acquire(a, kind: "tui")

      hub.touch(a.id)

      expect(events.last.data[:session]).to include(owner: "tui")
    ensure
      lock&.release
    end

    it "shows a one-turn run's session its saved status once the stop marker lands" do
      a = save_session(status: "idle")
      lock = acquire(a, kind: "tui")
      hub.scan
      events.clear

      Samagotchi::Session.mark_stopped(a.id, state_dir: state_dir)
      hub.scan

      expect(hub.snapshot.first[:status]).to eq("idle")
    ensure
      lock&.release
    end

    it "shows a worker being stopped as not up, and the session stopped" do
      a = save_session(status: "idle")
      lock = acquire(a)
      File.write(File.join(lock_dir(a), "bridge.json"), JSON.generate(port: 4321))
      hub.scan
      events.clear

      Samagotchi::Session.mark_stopped(a.id, state_dir: state_dir)
      hub.scan

      expect(hub.snapshot.first).to include(bridge_up: false, status: "stopped")
    ensure
      lock&.release
    end

    it "runs the retention sweep on the full-probe tick" do
      manager = double("manager", session_owner: nil)
      hub = described_class.new(state_dir: state_dir, manager: manager, now: -> { clock.first })
      FileUtils.mkdir_p(state_dir)

      expect(manager).to receive(:retention_sweep_if_due).with(state_dir: state_dir).twice
      hub.scan
      hub.instance_variable_get(:@sweep_thread).join
      clock[0] += 1.0
      hub.scan
      clock[0] += described_class::FULL_PROBE_INTERVAL
      hub.scan
      hub.stop
    end
  end

  describe "the tick thread" do
    it "scans on its own once started, and stops when told" do
      hub = described_class.new(state_dir: state_dir, scan_interval: 0.01, installed_versions: installed)
      seen = Queue.new
      hub.subscribe(->(event) { seen << event.type })
      hub.start
      hub.start
      ticker = hub.instance_variable_get(:@thread)
      a = save_session

      expect(seen.pop(timeout: 2)).to eq("session")
      hub.stop
      expect(hub).to be_stopped
      # The stop joined the tick thread: nothing scans after it.
      expect(ticker).not_to be_alive
      File.delete(File.join(state_dir, "#{a.id}.json"))
      expect(seen).to be_empty
    end

    it "logs a tick that raises and keeps going" do
      dir = Dir.mktmpdir
      Samagotchi::Log.configure(path: File.join(dir, "chi.log"))
      hub = described_class.new(state_dir: state_dir, scan_interval: 0.01, installed_versions: installed)
      calls = Queue.new
      allow(hub).to receive(:scan) do
        calls << 1
        raise "boom" if calls.size == 1
      end

      hub.start
      3.times { calls.pop(timeout: 2) }
      hub.stop

      records = File.open(File.join(dir, "chi.log")) { |io| Samagotchi::LogLine.each_record(io).to_a }
      expect(records.map { |r| [r.tag, r.event, r.fields["error"]] }).to include(%w[web hub_scan_failed RuntimeError])
    ensure
      FileUtils.remove_entry(dir)
    end
  end

  describe "#subscribe" do
    it "hands the subscriber the snapshot as the same step, so no stale event can follow it" do
      a = save_session
      hub.scan

      handle, snapshot = hub.subscribe(->(_e) {}, snapshot: true)

      expect(snapshot.map { |s| s[:id] }).to eq([a.id])
      expect(handle).to respond_to(:unsubscribe)
    end
  end

  describe "the newest installed chi" do
    it "is a `chi` event on the full probe when it changes, and #installed has it" do
      installed.newest = "0.18.1"
      hub.scan
      expect(events.map { |e| [e.type, e.data] }).to eq([["chi", { version: Samagotchi::VERSION, installed: "0.18.1",
                                                                   available: nil, update_blocked: nil, auto: "off",
                                                                   restart: "idle", auto_offers: nil }]])
      expect(hub.installed).to eq("0.18.1")
      expect(hub.chi_state).to eq(version: Samagotchi::VERSION, installed: "0.18.1", available: nil, update_blocked: nil, auto: "off",
                                  restart: "idle", auto_offers: nil)

      installed.newest = "0.19.0"
      hub.scan # not a full probe yet: nothing
      expect(types).to eq(%w[chi])
    end

    it "is looked at again on the next full probe only, and an unchanged answer is no event" do
      clock = 0.0
      hub = described_class.new(state_dir: state_dir, installed_versions: installed, now: -> { clock })
      seen = []
      hub.subscribe(->(event) { seen << event })
      installed.newest = "0.18.1"
      hub.scan
      clock += Samagotchi::Web::SessionHub::FULL_PROBE_INTERVAL
      hub.scan
      expect(seen.map(&:type)).to eq(%w[chi])

      installed.newest = "0.19.0"
      clock += Samagotchi::Web::SessionHub::FULL_PROBE_INTERVAL
      hub.scan
      expect(seen.map { |e| e.data[:installed] }).to eq(%w[0.18.1 0.19.0])
    end

    it "survives a detector that raises" do
      allow(installed).to receive(:newest).and_raise(Errno::EACCES)
      expect { hub.scan }.not_to raise_error
      expect(hub.installed).to be_nil
    end

    it "emits a complete chi frame when update availability changes" do
      hub.update_available(available: "99.0.0", blocked: "bundler")

      expect(events.last.data).to eq(version: Samagotchi::VERSION, installed: nil, available: "99.0.0",
                                     update_blocked: "bundler", auto: "off", restart: "idle", auto_offers: nil)
    end

    it "publishes chi update progress and keeps the latest state for event snapshots" do
      data = { state: "running", rows: [], progress: "installing samagotchi 99.0.0" }

      hub.publish_update(**data)

      expect(events.last.type).to eq("chi_update")
      expect(events.last.data).to eq(data)
      expect(hub.update_state).to eq(data)
    end

    it "marks an automatic run's frames, and only those" do
      hub.publish_update(state: "running", rows: [], operation: "install", version: "99.0.0", auto: true)
      expect(events.last.data).to eq(state: "running", rows: [], operation: "install", version: "99.0.0", auto: true)
      expect(hub.update_state).to include(auto: true)

      hub.publish_update(state: "done", rows: [], operation: "install", version: "99.0.0")
      expect(events.last.data).not_to include(:auto)
    end

    it "publishes an automatic update's notice as its own event, not kept for a snapshot" do
      hub.publish_update(state: "done", rows: [], operation: "install")
      hub.publish_notice(kind: "failed", version: "99.0.0", detail: "boom")

      expect(events.last.type).to eq("chi_notice")
      expect(events.last.data).to eq(kind: "failed", version: "99.0.0", detail: "boom")
      expect(hub.update_state).to eq(state: "done", rows: [], operation: "install")
    end

    it "names update.auto and update.restart in the chi state" do
      expect(described_class.new(state_dir: state_dir, update_auto: "install").chi_state).to include(auto: "install")
      expect(described_class.new(state_dir: state_dir, update_restart: "never").chi_state).to include(restart: "never")
    end

    it "retains the update operation and target version for a new tab's snapshot" do
      data = { state: "running", rows: [], operation: "install", version: "99.0.0" }

      hub.publish_update(**data)

      expect(events.last.data).to eq(data)
      expect(hub.update_state).to eq(data)
    end
  end

  describe "#hub_registry" do
    it "follows a hosts: edit made while chi web runs, and keeps the registry while hosts: stay" do
      a = { "box" => { name: "box", host: "a", port: 1 } }
      b = a.merge("new" => { name: "new", host: "b", port: 2 })
      hosts = a
      allow(Samagotchi::HostConfig).to receive(:all) { hosts }
      built = []
      allow(Samagotchi::HostRegistry).to receive(:new) do |hosts_config:, **|
        built << hosts_config.keys
        Object.new
      end

      first = hub.send(:hub_registry)
      expect(hub.send(:hub_registry)).to be(first)
      expect(built).to eq([%w[box]])

      hosts = b
      second = hub.send(:hub_registry)
      expect(second).not_to be(first)
      expect(built).to eq([%w[box], %w[box new]])
      expect(hub.send(:hub_registry)).to be(second)
      expect(built).to eq([%w[box], %w[box new]])
    end
  end

  describe "the schedule tick (schedule.auto_tick, docs/scheduling.md)" do
    def hub_with(auto, now: nil)
      hub = described_class.new(state_dir: state_dir, installed_versions: installed, now: now)
      schedules = Samagotchi::Schedules.new(state_dir: state_dir)
      allow(Samagotchi::Schedules).to receive(:new).and_return(schedules)
      allow(schedules).to receive(:tick)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(auto)
      allow(Samagotchi::Config).to receive(:get).with("schedule.tick_interval_minutes").and_return(5)
      [hub, schedules]
    end

    it "ticks the schedules when auto_tick is on, once per tick_interval_minutes" do
      hub, schedules = hub_with(true)
      ticked = Queue.new
      allow(schedules).to receive(:tick) { ticked << true }

      hub.schedule_tick
      pop!(ticked, "schedule tick to start")
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)
      expect(schedules).to have_received(:tick).once

      hub.schedule_tick # still inside the interval: the hub does not tick twice
      expect(schedules).to have_received(:tick).once
    end

    it "keeps scans responsive and skips another due tick while one is in flight" do
      clock = [0.0]
      hub, schedules = hub_with(true, now: -> { clock.first })
      started = Queue.new
      release = Queue.new
      first_scan_done = Queue.new
      second_scan_done = Queue.new
      allow(schedules).to receive(:tick) do
        started << true
        release.pop(timeout: 5)
      end

      first_scan = Thread.new { hub.scan; first_scan_done << true }
      pop!(started, "schedule tick to start")
      pop!(first_scan_done, "scan with a running schedule tick")

      clock[0] += 301
      second_scan = Thread.new { hub.scan; second_scan_done << true }
      pop!(second_scan_done, "scan during another due schedule tick")
      expect(schedules).to have_received(:tick).once

      release << true
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)
      join!(first_scan, "first hub scan")
      join!(second_scan, "second hub scan")
    ensure
      release << true if release
      [first_scan, second_scan].compact.each { |thread| join!(thread, "schedule hub thread") }
    end

    it "joins the running schedule tick when stopping" do
      hub, schedules = hub_with(true)
      started = Queue.new
      release = Queue.new
      stopped = Queue.new
      allow(schedules).to receive(:tick) do
        started << true
        release.pop(timeout: 5)
      end

      thread = hub.schedule_tick
      expect(started.pop(timeout: 2)).to be(true)
      stopper = Thread.new { hub.stop; stopped << true }

      expect(stopped.pop(timeout: 0.05)).to be_nil
      release << true
      expect(stopped.pop(timeout: 2)).to be(true)
      expect(thread).not_to be_alive
    ensure
      release << true if release
      stopper&.join
    end

    # A condition's CMD (Schedules::ConditionPart) is killed when chi web stops.
    it "hands the tick a cancel that turns true once the hub stops" do
      hub, schedules = hub_with(true)
      cancel = nil
      allow(schedules).to receive(:tick) { |now:, cancelled:| cancel = cancelled }

      hub.run_schedule_tick
      expect(cancel.call).to be(false)
      hub.stop
      expect(cancel.call).to be(true)
    end

    # A schedule some ticker (cron, run-now) turned off by its budget: the
    # notice it left in schedules.json, as Schedules#skipped writes it.
    def disabled_by_cron(title: "Heartbeat", at: Time.now.utc)
      session = save_session
      schedules = Samagotchi::Schedules.new(state_dir: state_dir)
      entry = schedules.add(target: session.id, prompt: "Audit", recurrence: Samagotchi::Schedules.recurrence(every: "1m"),
                            title: title)
      schedules.send(:write_under_lock) do |file|
        file.entries.map! do |stored|
          stored.with(enabled: false, skips: 12,
                      disabled_notice: { kind: "skipped", count: 12, reason: "the session is running a turn",
                                         at: at.iso8601 })
        end
      end
      [entry, session, at]
    end

    def disabled_events(list = events) = list.select { |event| event.type == "schedule_disabled" }

    it "emits one schedule_disabled for a notice another ticker left, after its own tick" do
      hub, = hub_with(true)
      hub.subscribe(->(event) { events << event })
      entry, session, at = disabled_by_cron
      expect(Samagotchi::Log).not_to receive(:warn).with(:web, "schedule_tick_failed", anything)

      hub.run_schedule_tick

      expect(disabled_events.map(&:data)).to eq([
        { id: entry.id, title: "Heartbeat", kind: "skipped", count: 12, reason: "the session is running a turn",
          session_id: session.id, at: at.iso8601 }
      ])
    end

    it "emits it once, though the scan's pass and its own tick both claim" do
      hub, = hub_with(true)
      hub.subscribe(->(event) { events << event })
      disabled_by_cron

      hub.schedule_tick
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)
      hub.run_schedule_tick

      expect(disabled_events.size).to eq(1)
    end

    it "emits it with auto_tick off too, and never ticks" do
      hub, schedules = hub_with(false)
      hub.subscribe(->(event) { events << event })
      entry, = disabled_by_cron

      hub.schedule_tick
      hub.schedule_tick

      expect(disabled_events.map { |event| event.data[:id] }).to eq([entry.id])
      expect(schedules).not_to have_received(:tick)
    end

    it "keeps a notice present at start-up for the first ticking scan, not the seeding one" do
      hub, = hub_with(false)
      hub.subscribe(->(event) { events << event })
      entry, = disabled_by_cron

      hub.scan(tick: false)
      expect(disabled_events).to eq([])

      hub.scan
      expect(disabled_events.map { |event| event.data[:id] }).to eq([entry.id])
    end

    # schedules-s1.code-review.md L2: a claim that found the lock held (a
    # tick at work) waited a whole interval for the next one.
    it "tries a claim that found the lock held again at the next scan, and one that found no notice an interval later" do
      clock = [0.0]
      hub, schedules = hub_with(false, now: -> { clock.first })
      hub.subscribe(->(event) { events << event })
      entry, = disabled_by_cron

      File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        hub.schedule_tick
        expect(disabled_events).to eq([])
      end
      clock[0] += 1
      hub.schedule_tick
      expect(disabled_events.map { |event| event.data[:id] }).to eq([entry.id])

      allow(schedules).to receive(:claim_disabled_notices).and_call_original
      clock[0] += 1
      hub.schedule_tick
      expect(schedules).not_to have_received(:claim_disabled_notices)
      clock[0] += 300
      hub.schedule_tick
      expect(schedules).to have_received(:claim_disabled_notices).once
    end

    it "logs an unreadable schedules.json and goes on" do
      hub, schedules = hub_with(false)
      hub.subscribe(->(event) { events << event })
      allow(schedules).to receive(:claim_disabled_notices).and_raise(Samagotchi::Schedules::Corrupt, "bad")
      expect(Samagotchi::Log).to receive(:warn).with(:web, "schedule_notices_failed",
                                                     hash_including(error: "Samagotchi::Schedules::Corrupt"))

      hub.schedule_tick
      expect(disabled_events).to eq([])
    end

    it "emits nothing and logs nothing for a tick result that is not a Tick" do
      hub, schedules = hub_with(true)
      hub.subscribe(->(event) { events << event })
      allow(Samagotchi::Log).to receive(:warn)
      [nil, Queue.new].each do |result|
        allow(schedules).to receive(:tick).and_return(result)
        hub.run_schedule_tick
      end

      expect(events.map(&:type)).not_to include("schedule_disabled")
      expect(Samagotchi::Log).not_to have_received(:warn)
    end

    it "never ticks when auto_tick is off" do
      hub, schedules = hub_with(false)

      hub.schedule_tick
      hub.schedule_tick
      expect(schedules).not_to have_received(:tick)
    end

    it "returns the thread it started, or nil when it started none" do
      hub, schedules = hub_with(true)
      started = Queue.new
      release = Queue.new
      allow(schedules).to receive(:tick) do
        started << true
        release.pop(timeout: 5)
      end

      thread = hub.schedule_tick
      expect(thread).to be_a(Thread)
      expect(started.pop(timeout: 2)).to be(true)
      expect(hub.schedule_tick).to be_nil # a tick is in flight

      release << true
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)

      off_hub, = hub_with(false)
      expect(off_hub.schedule_tick).to be_nil
    ensure
      release << true if release
    end

    it "schedule_tick_running? is true while the tick waits and false after" do
      hub, schedules = hub_with(true)
      started = Queue.new
      release = Queue.new
      allow(schedules).to receive(:tick) do
        started << true
        release.pop(timeout: 5)
      end

      hub.schedule_tick
      expect(started.pop(timeout: 2)).to be(true)
      expect(hub.schedule_tick_running?).to be(true)

      release << true
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)
      expect(hub.schedule_tick_running?).to be(false)
    ensure
      release << true if release
    end

    it "drain_schedule_tick returns false while the tick waits and true once it is released" do
      hub, schedules = hub_with(true)
      started = Queue.new
      release = Queue.new
      allow(schedules).to receive(:tick) do
        started << true
        release.pop(timeout: 5)
      end

      hub.schedule_tick
      expect(started.pop(timeout: 2)).to be(true)

      expect(hub.drain_schedule_tick(timeout: 0.05)).to be(false)

      release << true
      expect(hub.drain_schedule_tick(timeout: 5)).to be(true)
    ensure
      release << true if release
    end
  end

  # The schedules waiting on a session (summary schedule_marks: the notice
  # strip under the session bar, the card's badge). The hub caches
  # Schedules.session_marks and reads it again only when schedules.json or
  # the sessions folder changed, or the disabled-notice claim came due.
  describe "the schedules waiting on a session (schedule_marks)" do
    let(:clock) { [0.0] }
    # No retention sweep: its .last_retention stamp is a change of the sessions folder.
    let(:manager) { double("manager", retention_sweep_if_due: nil).tap { |m| allow(m).to receive(:session_owner).and_return(nil) } }
    let(:hub) do
      described_class.new(state_dir: state_dir, installed_versions: installed, manager: manager, now: -> { clock.first })
    end
    let(:schedules) { Samagotchi::Schedules.new(state_dir: state_dir) }

    def marks_of(id)
      hub.snapshot.find { |summary| summary[:id] == id }[:schedule_marks]
    end

    # A skip as a ticker writes it: the counter and the history row.
    def record_skip(entry_id, detail)
      data = JSON.parse(File.read(schedules.path))
      row = data["schedules"].find { |entry| entry["id"] == entry_id }
      row["skips"] = row["skips"].to_i + 1
      row["history"] = Array(row["history"]) + [{ "at" => Time.now.utc.iso8601, "status" => "skipped", "detail" => detail }]
      File.write(schedules.path, JSON.generate(data))
    end

    before { allow(Samagotchi::Config).to receive(:get).and_call_original }

    it "carries a stopped session's schedule from the first scan, none on another session" do
      stopped = save_session
      other = save_session
      entry = schedules.add(target: stopped.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"),
                            title: "nightly reflect")
      Samagotchi::Session.mark_stopped(stopped.id, state_dir: state_dir)

      hub.scan(tick: false)

      expect(marks_of(stopped.id)).to eq([{ id: entry.id, title: "nightly reflect", skips: 0, max_skips: 12,
                                            kind: "stopped", reason: nil }])
      expect(marks_of(other.id)).to eq([])
    end

    it "re-emits the target's session event when a skip is written to schedules.json" do
      session = save_session
      other = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      hub.scan(tick: false)
      expect(marks_of(session.id)).to eq([])
      events.clear

      record_skip(entry.id, "a turn is running in it")
      hub.scan(tick: false)

      expect(events.map { |event| [event.type, event.data[:session][:id]] }).to eq([["session", session.id]])
      expect(events.first.data[:session][:schedule_marks])
        .to eq([{ id: entry.id, title: nil, skips: 1, max_skips: 12, kind: "other", reason: "a turn is running in it" }])
      expect(marks_of(other.id)).to eq([])
    end

    it "lights a session that stops, from the cache, and drops it when it starts with no skip" do
      session = save_session
      schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      FileUtils.mkdir_p(session_dir(session)) # its folder made: a stop changes nothing in the sessions folder
      hub.scan(tick: false)
      allow(Samagotchi::Schedules).to receive(:session_marks).and_call_original

      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      hub.scan(tick: false)
      expect(marks_of(session.id).map { |mark| mark[:kind] }).to eq(["stopped"])

      FileUtils.rm_f(File.join(session_dir(session), Samagotchi::Session::STOPPED_FILE))
      File.utime(Time.now + 5, Time.now + 5, session_dir(session))
      hub.scan(tick: false)
      expect(marks_of(session.id)).to eq([])
      expect(Samagotchi::Schedules).not_to have_received(:session_marks)
    end

    # N1 (a): a one-turn run on a stopped session shows its own status, not
    # stopped, while every firing skips as stopped: the bar names the schedule.
    it "names a stopped skip's schedule while a one-turn run holds the stopped session" do
      session = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      allow(manager).to receive(:session_owner).and_return(Samagotchi::OwnerLock::Owner.new(pid: Process.pid, kind: "tui"))
      record_skip(entry.id, Samagotchi::Schedules::BusyPart::BUSY_WORDS[:stopped])

      hub.scan(tick: false)

      summary = hub.snapshot.find { |row| row[:id] == session.id }
      expect(summary[:status]).not_to eq(Samagotchi::Session::STATUS_STOPPED)
      expect(summary[:schedule_marks].map { |mark| [mark[:id], mark[:kind]] }).to eq([[entry.id, "stopped"]])

      # The run saves its session: the summary is built again, the marks with it.
      File.utime(Time.now + 5, Time.now + 5, Samagotchi::Session.session_file(session.id, state_dir: state_dir))
      hub.scan(tick: false)
      expect(marks_of(session.id).map { |mark| mark[:kind] }).to eq(["stopped"])
    end

    # N1 (b): Stop during a chain firing in flight: the Stop sheet
    # (Schedules.waiting_on) and the bar both name the schedule.
    it "names a schedule whose firing is in flight once its session stops, as the Stop sheet does" do
      session = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      data = JSON.parse(File.read(schedules.path))
      data["schedules"].first.merge!("firing_since" => Time.now.utc.iso8601, "firing_token" => "t", "skips" => 2)
      File.write(schedules.path, JSON.generate(data))
      FileUtils.mkdir_p(session_dir(session))
      hub.scan(tick: false)
      expect(marks_of(session.id)).to eq([])

      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      hub.scan(tick: false)

      expect(Samagotchi::Schedules.waiting_on(session.id, state_dir: state_dir)).to eq([{ id: entry.id, title: nil }])
      expect(marks_of(session.id)).to eq([{ id: entry.id, title: nil, skips: 0, max_skips: 12, kind: "stopped", reason: nil }])
    end

    it "reads the schedules again only on its three triggers, never on a scan where nothing changed" do
      session = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(false)
      allow(Samagotchi::Config).to receive(:get).with("schedule.tick_interval_minutes").and_return(5)
      count = 0
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original { |original, **kw| count += 1; original.call(**kw) })

      hub.scan(tick: false) # the first look
      hub.scan(tick: false)
      hub.scan(tick: false)
      expect(count).to eq(1)

      record_skip(entry.id, "a turn is running in it") # (a) schedules.json
      hub.scan(tick: false)
      hub.scan(tick: false)
      expect(count).to eq(2)

      save_session # (b) the sessions folder: at most once every 5 s
      hub.scan(tick: false)
      expect(count).to eq(2)
      clock[0] += 5
      hub.scan(tick: false)
      hub.scan(tick: false)
      expect(count).to eq(3)

      hub.scan # (c) the disabled-notice claim came due: read at the next scan
      hub.scan(tick: false)
      expect(count).to eq(4)
      hub.scan # inside the claim's interval: nothing
      hub.scan(tick: false)
      expect(count).to eq(4)
      clock[0] += 301
      hub.scan
      hub.scan(tick: false)
      expect(count).to eq(5)
    end

    it "reads the schedules again for a changing sessions folder at most once every 5 s, the last change not lost" do
      session = save_session
      schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      count = 0
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original do |original, **kw|
        count += 1
        original.call(**kw)
      end)
      hub.scan(tick: false)
      expect(count).to eq(1)

      4.times do
        clock[0] += 1
        save_session # a worker saving every second, as during a turn
        hub.scan(tick: false)
      end
      expect(count).to eq(1)
      clock[0] += 1
      hub.scan(tick: false)
      expect(count).to eq(2)
      clock[0] += 10 # nothing changed since: no read
      hub.scan(tick: false)
      expect(count).to eq(2)
    end

    # N2: two scans at once (the tick thread's, AutoUpdate#finish's): the
    # read decided first may finish last; it is dropped, never swapped in
    # over the newer one.
    it "never swaps an older read of the marks in after a newer one" do
      session = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      reads = 0
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original do |original, **kw|
        reads += 1
        older = original.call(**kw)
        if reads == 1
          record_skip(entry.id, "a turn is running in it")
          hub.scan(tick: false) # decided after this read, finished before it
        end
        older
      end)

      hub.scan(tick: false)

      expect(reads).to eq(2)
      expect(marks_of(session.id)).to eq([{ id: entry.id, title: nil, skips: 1, max_skips: 12, kind: "other",
                                            reason: "a turn is running in it" }])
    end

    it "reads the schedules outside the projection's lock, and swaps them in under it" do
      session = save_session
      schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      monitor = hub.instance_variable_get(:@monitor)
      held = []
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original do |original, **kw|
        held << monitor.mon_owned?
        original.call(**kw)
      end)
      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)

      hub.scan(tick: false)

      expect(held).to eq([false])
      expect(marks_of(session.id).map { |mark| mark[:kind] }).to eq(["stopped"])
    end

    # The marks walk the projection's own rows (.chain_row), never a session listing.
    it "walks the projection's rows: no session listing, and an archive alone moves the mark" do
      first = save_session
      second = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: "/tmp/proj",
                                               continues: first.id).tap { |s| s.save(state_dir: state_dir) }
      entry = schedules.add(target: first.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      record_skip(entry.id, "a turn is running in it")
      [first, second].each { |s| FileUtils.mkdir_p(session_dir(s)) }
      given = []
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original do |original, **kw|
        given << kw[:sessions]
        original.call(**kw)
      end)
      expect(Samagotchi::Session).not_to receive(:list)

      hub.scan(tick: false)
      expect(marks_of(second.id).map { |mark| mark[:id] }).to eq([entry.id])
      expect(given.last.map(&:id)).to contain_exactly(first.id, second.id)

      # A marker write in the session's own folder: the sessions folder's mtime stays.
      folder = File.stat(state_dir).mtime
      Samagotchi::ArchiveStore.archive(second.id, state_dir: state_dir)
      expect(File.stat(state_dir).mtime).to eq(folder)
      clock[0] += 5
      hub.scan(tick: false)

      expect(given.size).to eq(2)
      expect(given.last.find { |row| row.id == second.id }.archived).to be(true)
      expect(marks_of(second.id)).to eq([])
    end

    it "gives the rows the id inside each file and leaves a scratch session out" do
      kept = save_session
      scratch = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: "/tmp/proj")
      scratch.scratch = true
      scratch.save(state_dir: state_dir)
      renamed = save_session
      file_name = SecureRandom.uuid
      File.rename(Samagotchi::Session.session_file(renamed.id, state_dir: state_dir),
                  Samagotchi::Session.session_file(file_name, state_dir: state_dir))
      # Its folder with it: the messages file is there (a listing checks it).
      File.rename(Samagotchi::Session.session_dir(renamed.id, state_dir: state_dir),
                  Samagotchi::Session.session_dir(file_name, state_dir: state_dir))
      schedules.add(target: kept.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      given = nil
      allow(Samagotchi::Schedules).to(receive(:session_marks).and_wrap_original do |original, **kw|
        given = kw[:sessions]
        original.call(**kw)
      end)

      hub.scan(tick: false)

      expect(given.map(&:id)).to contain_exactly(kept.id, renamed.id)
    end

    it "reads no archive marker for the rows of summaries built from their sessions" do
      session = save_session
      entry = schedules.add(target: session.id, prompt: "Reflect", recurrence: Samagotchi::Schedules.recurrence(every: "1d"))
      hub.scan(tick: false)
      record_skip(entry.id, "a turn is running in it")
      from_rows = 0
      allow(Samagotchi::ArchiveStore).to(receive(:archived?).and_wrap_original do |original, *args|
        from_rows += 1 if caller.any? { |line| line.include?("chain_row") }
        original.call(*args)
      end)

      hub.scan(tick: false)

      expect(marks_of(session.id).map { |mark| mark[:skips] }).to eq([1])
      expect(from_rows).to eq(0)
    end

    it "takes a row's archive flag from its summary, read again when the summary is older than the session" do
      session = save_session
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      newer = Samagotchi::Session.summary_from_file(Samagotchi::Session.session_file(session.id, state_dir: state_dir))
      built = described_class::Entry.new(session: session, summary: { archived: false }, summary_of: session)
      failed = described_class::Entry.new(session: newer, summary: { archived: false }, summary_of: session)

      expect(described_class.chain_row(built, state_dir: state_dir).archived).to be(false)
      expect(described_class.chain_row(failed, state_dir: state_dir))
        .to eq(Samagotchi::SessionChain::Links::Row.new(id: session.id, continues: nil, archived: true,
                                                        created_at: newer.created_at))
      expect(described_class.chain_row(described_class::Entry.new(session: session), state_dir: state_dir)).to be_nil
    end

    it "is no marks, and no error, for a payload of a schedules.json that isn't JSON" do
      session = save_session
      FileUtils.mkdir_p(root)
      File.write(schedules.path, "{ not json")

      hub.scan(tick: false)

      expect(marks_of(session.id)).to eq([])
    end
  end
end
