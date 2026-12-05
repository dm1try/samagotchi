# frozen_string_literal: true

require "stringio"
require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session_archive_command"
require "samagotchi/owner_lock"
require "samagotchi/tools/task_runtime"
require "support/task_dirs"
require_relative "support/remote_backend"

# `chi sessions archive|unarchive ID...` and `chi sessions list --archived`.
RSpec.describe "chi sessions archive" do
  let(:xdg_state) { Dir.mktmpdir("chi-sessions-archive") }
  let(:state_dir) { Samagotchi::Session.default_state_dir(env: { "XDG_STATE_HOME" => xdg_state }) }
  let(:locks) { [] }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  after do
    locks.each(&:release)
    FileUtils.rm_rf(xdg_state)
  end

  # Not test runs, so the list lines don't gain [test] when CI is set.
  def make(prompt, id: nil, owner: nil, parent: nil, scratch: false)
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/app",
                                    parent_id: parent&.id, scratch: scratch, test_run: false, now: next_stamp).tap do |s|
      s.id = id if id
      s.last_prompt = prompt
      s.save(state_dir: state_dir, now: next_stamp)
      locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(s.id, state_dir: state_dir), kind: owner) if owner
    end
  end

  def archived?(session) = Samagotchi::ArchiveStore.archived?(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))

  def run(action, *argv)
    Samagotchi::SessionArchiveCommand.new(action, argv, stdout: out, stderr: err, state_dir: state_dir,
                                                        access: backend_access(state_dir)).run
  end

  RemoteBackend.both(self) do
    it "archives each session by id or prefix, one line each, delegates with it" do
      parent = make("parent", id: "aaaa1111-0000")
      # A random id could start with aaaa too (1 in 65536): then the prefix
      # names two sessions.
      make("child", id: "eeee5555-0000", parent: parent)
      plain = make("plain", id: "bbbb2222-0000")

      expect(run("archive", "aaaa", plain.id)).to eq(0)

      expect(out.string).to eq("aaaa1111  archived (and 1 delegate)\nbbbb2222  archived\n")
      expect(archived?(parent) && archived?(plain)).to be(true)
    end

    it "refuses a busy session, a one-shot's and a scratch one, archives the rest, and exits 1" do
      busy = make("busy", id: "aaaa1111-0000", owner: "worker")
      Samagotchi::Session.load(busy.id, state_dir: state_dir).tap { |s| s.status = Samagotchi::Session::STATUS_RUNNING }.save(state_dir: state_dir)
      make("open", id: "bbbb2222-0000", owner: "tui")
      make("scratch", id: "cccc3333-0000", scratch: true)
      fine = make("fine", id: "dddd4444-0000")

      expect(run("archive", "aaaa", "bbbb", "cccc", "dddd")).to eq(1)

      expect(out.string).to eq(<<~TEXT)
        aaaa1111  refused: a turn is running; wait for it or cancel it first
        bbbb2222  refused: it is in use by a one-turn chi --non-interactive run or an older chi's terminal; let it finish first
        cccc3333  refused: a scratch session is deleted when you leave; nothing to archive
        dddd4444  archived
      TEXT
      expect(archived?(fine)).to be(true)
      expect(archived?(busy)).to be(false)
    end

    it "tells a one-shot on a delegate from one on the session itself" do
      parent = make("parent", id: "aaaa1111-0000")
      make("child", id: "eeee5555-0000", parent: parent, owner: "tui")

      expect(run("archive", "aaaa")).to eq(1)
      expect(out.string).to eq("aaaa1111  refused: a delegate of it is in use by a one-turn chi --non-interactive run or an older chi's terminal; let it finish first\n")
    end

    it "unarchives, says so for one that isn't archived, and names an unknown id" do
      session = make("back", id: "aaaa1111-0000")
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)

      expect(run("unarchive", "aaaa", "aaaa1111-0000", "nope")).to eq(1)

      expect(out.string).to eq("aaaa1111  unarchived\naaaa1111  not archived\n")
      expect(err.string).to include("chi sessions unarchive: no session nope")
      expect(archived?(session)).to be(false)
    end

    it "prints its usage for no ids" do
      expect(run("archive")).to eq(2)
      expect(err.string).to include("Usage: chi sessions archive [--stop-tasks] (ID|PREFIX)...")
    end

    it "exits 2 for unarchive --stop-tasks" do
      session = make("back", id: "aaaa1111-0000")

      expect(run("unarchive", "--stop-tasks", session.id)).to eq(2)
      expect(err.string).to include("chi sessions unarchive: unknown option --stop-tasks")
    end

    describe "a session whose background task still runs" do
      include TaskDirs

      let(:runtime) { Samagotchi::Tools::TaskRuntime }

      around { |example| with_task_dir { |root| @root = root and example.run } }

      def with_task(prompt, id:, command: "sleep 30")
        session = make(prompt, id: id)
        record, error = runtime.create_task(command)
        raise error if error

        Samagotchi::Session.load(session.id, state_dir: state_dir).tap do |s|
          s.working_directory = @root
          s.messages = [{ role: "tool_response", content: "[task_create]\ntask_id: #{record.id}" }]
          s.save(state_dir: state_dir)
        end
        [session, record]
      end

      it "refuses, naming it, and exits 1; --stop-tasks stops it and archives" do
        session, record = with_task("busy", id: "aaaa1111-0000", command: "sleep 30.41")

        expect(run("archive", session.id)).to eq(1)
        expect(out.string).to eq("aaaa1111  refused: background tasks it started are still running: sleep 30.41 " \
                                 "(--stop-tasks stops them first)\n")
        expect(archived?(session)).to be(false)
        expect(runtime.load_record(record.id)).to be_running

        expect(run("archive", "--stop-tasks", session.id)).to eq(0)
        expect(out.string).to end_with("aaaa1111  archived (stopped 1 background task)\n")
        expect(archived?(session)).to be(true)
        expect(runtime.load_record(record.id)).to have_attributes(status: "stopped", stop_reason: "stopped_by_user")
      end
    end

    # One run is a real bin/chi; the rest fork it (ChiCli#fork_chi).
  end

  describe "bin/chi" do
    let(:outside) { Dir.mktmpdir("chi-sessions-archive-cwd") }

    after { FileUtils.rm_rf(outside) }

    # chi sessions *args, forked or with +spawn+ a real process.
    def chi_sessions(*args, spawn: false)
      run_or_fork_chi("sessions", *args, spawn: spawn, env: { "XDG_STATE_HOME" => xdg_state }, chdir: outside)
    end

    it "archives, hides from list, and list --archived shows it marked (text and json)" do
      kept = make("kept")
      hidden = make("hidden one")

      out, err, status = chi_sessions("archive", hidden.id, spawn: true)
      expect(status.exitstatus).to eq(0), err
      expect(out).to eq("#{hidden.id[0, 8]}  archived\n")

      listed, = chi_sessions("list")
      expect(listed).to include(kept.id)
      expect(listed).not_to include(hidden.id)

      all, = chi_sessions("list", "--archived")
      expect(all).to include(kept.id)
      expect(all).to match(/#{hidden.id} .*hidden one \[archived\]$/)

      json, = chi_sessions("list", "--archived", "--format", "json")
      rows = JSON.parse(json).to_h { |row| [row["id"], row["archived"]] }
      expect(rows).to eq(kept.id => false, hidden.id => true)
    end

    it "keeps an archived session through a prune, and doesn't count it against --keep" do
      gone = make("gone")
      hidden = make("hidden")
      Samagotchi::ArchiveStore.archive(hidden.id, state_dir: state_dir)
      newest = make("newest")

      out, err, status = chi_sessions("prune", "--dry-run", "--days", "0", "--keep", "1")
      expect(status.exitstatus).to eq(0), err
      expect(out).to start_with("Would delete 1 sessions (kept 1, skipped 0)\n  #{gone.id}\n")
      expect(out).not_to include(hidden.id)
      expect(out).not_to include(newest.id)
    end

    it "names archive and unarchive in its usage and for an unknown subcommand" do
      help, = chi_sessions("--help")
      expect(help).to include("<list|stop|restart|archive|unarchive|delete|prune|clean|stats|migrate>")
      _, err, status = chi_sessions("nope")
      expect(err).to start_with("chi sessions: unknown subcommand nope\nUsage: chi sessions <list|stop|restart|archive|unarchive|delete|prune|clean|stats|migrate>")
      expect(status.exitstatus).to eq(2)
    end
  end
end
