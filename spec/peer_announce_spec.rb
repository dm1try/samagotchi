# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "stringio"
require "json"
require "socket"
require "securerandom"
require "samagotchi/peer_command"
require "samagotchi/peer_presence"
require "samagotchi/session_access/local"
require "samagotchi/session_manager"
require "samagotchi/session_row"
require "samagotchi/worker_link"

# chi peer announce (Claude Code's SessionStart hook) and chi peer pair --here (the pair script with no id): a
# Claude pairs with the chi session that waits for one, or the one live session of its project, with no id copied
# by hand. docs/peers.md, Pairing.
RSpec.describe "chi peer announce and pair --here" do
  let(:presence) { Samagotchi::PeerPresence }
  # Short: a socket path has a ~104-byte limit.
  let(:root) { File.realpath(Dir.mktmpdir("pa", "/tmp")) }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:project_dir) { File.join(root, "proj").tap { |d| FileUtils.mkdir_p(d) } }
  let(:access) { Samagotchi::SessionAccess::Local.new(state_dir: state_dir) }
  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:servers) { [] }
  let(:claude) { "c1aude00-0000-4000-8000-000000000001" }
  let(:sock) { socket("a") }
  let(:project) { Samagotchi::MemoryPaths.project_key(project_dir) }

  before do
    FileUtils.mkdir_p(state_dir)
    allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(nil)
  end

  after do
    servers.each(&:close)
    FileUtils.remove_entry(root)
  end

  def socket(name)
    path = File.join(root, "#{name}.sock")
    servers << UNIXServer.new(path)
    path
  end

  def saved_session(title: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: project_dir).tap do |s|
      s.title = title
      s.save(state_dir: state_dir)
    end
  end

  def hook_env(session: claude, address: sock, attended: "1", pid: Process.pid)
    { "CLAUDE_CODE_SESSION_ATTENDED" => attended, "CLAUDE_CODE_SESSION_ID" => session,
      "CLAUDE_CODE_MESSAGING_SOCKET" => address, "CLAUDE_PID" => pid.to_s }
  end

  def announce(env: hook_env, input: { "session_id" => env["CLAUDE_CODE_SESSION_ID"], "cwd" => project_dir, "source" => "startup" })
    command = Samagotchi::PeerCommand.new(%w[announce claude], stdin: StringIO.new(JSON.generate(input)), stdout: stdout,
                                                               stderr: stderr, state_dir: state_dir, access: access, env: env)
    command.run
  end

  def wait!(session, at: Time.now) = presence.wait!("claude", session: session.id, project: project, state_dir: state_dir, now: at)

  def link(id) = Samagotchi::PeerMailbox.link(id, "claude", state_dir: state_dir)

  describe "announce" do
    it "does not treat an unknown peer as Claude" do
      command = Samagotchi::PeerCommand.new(%w[announce vibe], stdin: StringIO.new("{}"), stdout: stdout,
                                                                stderr: stderr, state_dir: state_dir,
                                                                access: access, env: hook_env)
      expect(command.run).to eq(0)
      expect(stdout.string).to eq("")
      expect(presence.here("vibe", state_dir: state_dir)).to be_empty
    end

    it "lists the Claude here, pairs the one mark of its project and says so in one line (its start context)" do
      chi = saved_session(title: "Daily review\twith a\ttab")
      wait!(chi)

      expect(announce).to eq(0)

      expect(stdout.string).to eq("paired with chi #{chi.id[0, 8]} (Daily review with a tab): chi sends parts for you to " \
                                  "validate; answer with the chi-peer skill\n")
      expect(stderr.string).to eq("")
      expect(link(chi.id)).to have_attributes(address: sock, peer_session: claude, from: "Claude Code in #{project_dir}")
      expect(presence.waiting("claude", chi.id, state_dir: state_dir)).to be_nil
      expect(presence.find("claude", claude, state_dir: state_dir)).to have_attributes(address: sock, project: project,
                                                                                       pid: Process.pid, cwd: project_dir)
    end

    it "does nothing for a headless run (CLAUDE_CODE_SESSION_ATTENDED isn't 1): the mark stays" do
      chi = saved_session
      wait!(chi)

      expect(announce(env: hook_env(attended: "0"))).to eq(0)

      expect(stdout.string).to eq("")
      expect(presence.here("claude", state_dir: state_dir)).to eq([])
      expect(presence.waiting("claude", chi.id, state_dir: state_dir)).not_to be_nil
    end

    it "pairs none of two marks of its project and names both" do
      first = saved_session(title: "Plan")
      second = saved_session(title: "Review")
      wait!(first, at: Time.now - 30)
      wait!(second)

      announce

      expect(stdout.string).to eq("2 chi sessions wait for a Claude Code session here: #{first.id[0, 8]} (Plan), " \
                                  "#{second.id[0, 8]} (Review); ask your user which, then pair with chi <id>\n")
      expect([link(first.id), link(second.id)]).to eq([nil, nil])
    end

    it "two announces, one mark: one pairs, the other prints nothing" do
      chi = saved_session
      wait!(chi)
      other = socket("b")

      announce
      first = stdout.string.dup
      stdout.truncate(0)
      stdout.rewind
      announce(env: hook_env(session: "c1aude00-0000-4000-8000-000000000002", address: other))

      expect(first).to start_with("paired with chi #{chi.id[0, 8]}")
      expect(stdout.string).to eq("")
      expect(link(chi.id).peer_session).to eq(claude)
    end

    it "gives the mark back when the pairing is refused, and prints nothing" do
      chi = saved_session
      wait!(chi)
      allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(["other"])

      announce

      expect(stdout.string).to eq("")
      expect(presence.marks("claude", project: project, state_dir: state_dir).map(&:session)).to eq([chi.id])
    end

    it "a resume refreshes each pairing with the new socket, through the chain, and takes no mark" do
      chi = saved_session
      access.peer_pair(chi.id, "claude", address: sock, from: "Claude Code in x", peer_session: claude)
      waiting = saved_session
      wait!(waiting)
      fresh = socket("r")

      announce(env: hook_env(address: fresh), input: { "session_id" => claude, "cwd" => project_dir, "source" => "resume" })

      expect(stdout.string).to eq("chi #{chi.id[0, 8]}: pairing refreshed\n")
      expect(link(chi.id)).to have_attributes(address: fresh, peer_session: claude, from: "Claude Code in x")
      expect(link(waiting.id)).to be_nil
    end

    it "doesn't pair a session back that was unpaired, or paired with another Claude since" do
      unpaired = saved_session
      access.peer_pair(unpaired.id, "claude", address: sock, from: "x", peer_session: claude)
      access.peer_unpair(unpaired.id, "claude")
      taken = saved_session
      access.peer_pair(taken.id, "claude", address: sock, from: "x", peer_session: claude)
      access.peer_pair(taken.id, "claude", address: "/tmp/other.sock", from: "y", peer_session: "c1aude00-0000-4000-8000-000000000003")

      announce(env: hook_env(address: socket("r")), input: { "session_id" => claude, "cwd" => project_dir, "source" => "resume" })

      expect(stdout.string).to eq("")
      expect(link(unpaired.id)).to be_nil
      expect(link(taken.id).address).to eq("/tmp/other.sock")
      expect(presence.paired_sessions("claude", claude, state_dir: state_dir)).to eq([])
    end

    it "a /clear (a new session id on the same socket) keeps the pairing, renamed to the new id, and prints nothing" do
      chi = saved_session
      announce
      stdout.truncate(0)
      stdout.rewind
      access.peer_pair(chi.id, "claude", address: sock, from: "x", peer_session: claude)
      cleared = "c1aude00-0000-4000-8000-000000000009"

      announce(env: hook_env(session: cleared), input: { "session_id" => cleared, "cwd" => project_dir, "source" => "clear" })

      expect(stdout.string).to eq("")
      expect(presence.here("claude", state_dir: state_dir).map(&:session)).to eq([cleared])
      expect(link(chi.id)).to have_attributes(address: sock, peer_session: cleared)
      expect(presence.paired_sessions("claude", cleared, state_dir: state_dir)).to eq([chi.id])
    end

    it "exits 0 with nothing printed when chi's state can't be read, or the input is garbage" do
      FileUtils.chmod(0o500, File.dirname(state_dir))
      expect(announce).to eq(0)
      FileUtils.chmod(0o700, File.dirname(state_dir))
      expect(stdout.string).to eq("")

      command = Samagotchi::PeerCommand.new(%w[announce claude], stdin: StringIO.new("not json"), stdout: stdout,
                                                                 stderr: stderr, state_dir: state_dir, access: access, env: hook_env.except("CLAUDE_CODE_SESSION_ID"))
      expect(command.run).to eq(0)
      expect([stdout.string, stderr.string]).to eq(["", ""])
    end
  end

  # codex-peer's start hook: Codex gives the hook stdin only; the rollout's first line (a real one, ~19 KB) says a
  # fresh interactive Codex. Never a real Codex: CODEX_HOME is a tmpdir.
  describe "announce codex" do
    let(:fixture) { File.read(File.expand_path("fixtures/codex_rollout/session_meta_tui.jsonl", __dir__)) }
    let(:thread) { JSON.parse(fixture).dig("payload", "id") }
    let(:codex_home) { File.join(root, "codex") }
    let(:rollout) do
      File.join(codex_home, "sessions", "2026", "11", "29").then do |day|
        FileUtils.mkdir_p(day)
        File.join(day, "rollout-2026-11-29T18-32-39-#{thread}.jsonl")
      end
    end
    let(:codex_env) { { "CODEX_HOME" => codex_home } }

    before { stub_const("Samagotchi::CodexRollout::TRY_SECONDS", 0) }

    def codex_link(id) = Samagotchi::PeerMailbox.link(id, "codex", state_dir: state_dir)
    def codex_wait!(session, at: Time.now) = presence.wait!("codex", session: session.id, project: project, state_dir: state_dir, now: at)

    def codex_input(**over)
      { "session_id" => thread, "transcript_path" => rollout, "cwd" => project_dir, "hook_event_name" => "SessionStart",
        "model" => "gpt-6", "permission_mode" => "default", "source" => "startup" }.merge(over.transform_keys(&:to_s))
    end

    def announce_codex(input: codex_input, env: codex_env)
      Samagotchi::PeerCommand.new(%w[announce codex], stdin: StringIO.new(JSON.generate(input)), stdout: stdout, stderr: stderr,
                                                      state_dir: state_dir, access: access, env: env).run
    end

    def rollout_line(**payload)
      data = JSON.parse(fixture)
      data["payload"].merge!(payload.transform_keys(&:to_s))
      File.write(rollout, "#{JSON.generate(data)}\n")
    end

    it "takes the one mark of its project from a fresh interactive Codex, with its thread as address and peer session" do
      File.write(rollout, fixture)
      chi = saved_session(title: "Daily review")
      codex_wait!(chi)

      expect(announce_codex).to eq(0)

      expect(stdout.string).to eq("paired with chi #{chi.id[0, 8]} (Daily review): chi sends parts for you to validate; " \
                                  "answer with the chi-peer skill\n")
      expect(stderr.string).to eq("")
      expect(codex_link(chi.id)).to have_attributes(address: thread, peer_session: thread, from: "Codex in #{project_dir}")
      expect(presence.waiting("codex", chi.id, state_dir: state_dir)).to be_nil
      expect(presence.paired_sessions("codex", thread, state_dir: state_dir)).to eq([chi.id])
      expect(presence.here("codex", state_dir: state_dir)).to eq([])
    end

    it "ignores Claude's env (no CLAUDE_CODE_SESSION_ATTENDED needed), and Claude's announce ignores a Codex's stdin" do
      File.write(rollout, fixture)
      chi = saved_session
      codex_wait!(chi)

      announce(env: {}, input: codex_input)
      expect(stdout.string).to eq("")
      expect(announce_codex(env: codex_env.merge("CLAUDE_CODE_SESSION_ATTENDED" => "0"))).to eq(0)
      expect(stdout.string).to start_with("paired with chi #{chi.id[0, 8]}")
    end

    it "takes no mark from a codex exec, an exec resume, a resume, a clear, another thread_source or another id" do
      chi = saved_session
      codex_wait!(chi)

      rollout_line(originator: "codex_exec", source: "exec")
      announce_codex
      File.write(rollout, fixture)
      %w[resume clear compact fork].each { |source| announce_codex(input: codex_input(source: source)) }
      announce_codex(input: codex_input(hook_event_name: "UserPromptSubmit"))
      rollout_line(thread_source: "subagent")
      announce_codex
      rollout_line(id: "019a1b2c-0000-7000-8000-000000000000")
      announce_codex

      expect(stdout.string).to eq("")
      expect(codex_link(chi.id)).to be_nil
      expect(presence.waiting("codex", chi.id, state_dir: state_dir)).not_to be_nil
    end

    it "takes no mark for a symlinked rollout, one outside <codex home>/sessions (CODEX_HOME's, else ~/.codex), or an " \
       "unreadable or missing one" do
      chi = saved_session
      codex_wait!(chi)
      real = File.join(root, "real.jsonl")
      File.write(real, fixture)
      File.symlink(real, rollout)
      announce_codex
      announce_codex(input: codex_input(transcript_path: real))

      File.delete(rollout)
      File.write(rollout, fixture)
      allow(Dir).to receive(:home).and_return(File.join(root, "home"))
      announce_codex(env: {}) # ~/.codex is another folder: this rollout is outside it
      File.chmod(0o000, rollout)
      announce_codex unless Process.uid.zero?
      File.delete(rollout)
      announce_codex

      expect(stdout.string).to eq("")
      expect(presence.waiting("codex", chi.id, state_dir: state_dir)).not_to be_nil
    end

    it "reads ~/.codex without CODEX_HOME" do
      home = File.join(root, "home")
      allow(Dir).to receive(:home).and_return(home)
      day = File.join(home, ".codex", "sessions", "2026").tap { |d| FileUtils.mkdir_p(d) }
      File.write(File.join(day, "r.jsonl"), fixture)
      chi = saved_session
      codex_wait!(chi)

      announce_codex(input: codex_input(transcript_path: File.join(day, "r.jsonl")), env: {})
      expect(stdout.string).to start_with("paired with chi #{chi.id[0, 8]}")
    end

    it "names two marks, pairing neither" do
      File.write(rollout, fixture)
      first = saved_session(title: "Plan")
      second = saved_session(title: "Review")
      codex_wait!(first, at: Time.now - 30)
      codex_wait!(second)

      announce_codex

      expect(stdout.string).to eq("2 chi sessions wait for a Codex session here: #{first.id[0, 8]} (Plan), " \
                                  "#{second.id[0, 8]} (Review); ask your user which, then pair with chi <id>\n")
      expect([codex_link(first.id), codex_link(second.id)]).to eq([nil, nil])
    end

    it "takes no mark for a thread that has a pairing, and gives a refused pairing's mark back" do
      File.write(rollout, fixture)
      paired = saved_session
      access.peer_pair(paired.id, "codex", address: thread, from: "Codex in x", peer_session: thread)
      waiting = saved_session
      codex_wait!(waiting)

      announce_codex
      expect(stdout.string).to eq("")
      expect(codex_link(waiting.id)).to be_nil

      access.peer_unpair(paired.id, "codex")
      allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(["other"])
      announce_codex
      expect(stdout.string).to eq("")
      expect(presence.marks("codex", project: project, state_dir: state_dir).map(&:session)).to eq([waiting.id])
    end

    it "exits 0 with nothing printed when chi's state can't be read" do
      File.write(rollout, fixture)
      chi = saved_session
      codex_wait!(chi)
      FileUtils.chmod(0o000, state_dir)

      expect(announce_codex).to eq(0)
      FileUtils.chmod(0o700, state_dir)
      expect([stdout.string, stderr.string]).to eq(["", ""])
    end

    it "exits 0 with nothing printed for garbage stdin or a garbage rollout" do
      File.write(rollout, "{ not json\n")
      chi = saved_session
      codex_wait!(chi)

      expect(announce_codex).to eq(0)
      command = Samagotchi::PeerCommand.new(%w[announce codex], stdin: StringIO.new("not json"), stdout: stdout, stderr: stderr,
                                                                state_dir: state_dir, access: access, env: codex_env)
      expect(command.run).to eq(0)
      expect([stdout.string, stderr.string]).to eq(["", ""])
    end
  end

  describe "pair --here" do
    def pair_here(*extra)
      Dir.chdir(project_dir) do
        Samagotchi::PeerCommand.new(["pair", "claude", "--here", "--address", sock, "--from", "Claude Code in #{project_dir}", *extra],
                                    stdout: stdout, stderr: stderr, state_dir: state_dir, access: access).run
      end
    end

    def live_rows(*sessions)
      rows = sessions.map do |s|
        instance_double(Samagotchi::SessionRow, id: s.id, cwd: project_dir, title: s.title, desc: "proj · #{s.title}",
                                                status: "idle", live: true)
      end
      allow(access).to receive(:summaries).with(hash_including(live: true)).and_return(rows)
    end

    it "pairs the session that waits in this project, claiming its mark, with the peer session given" do
      chi = saved_session
      wait!(chi)

      expect(pair_here("--peer-session", claude)).to eq(0)

      expect(stdout.string).to eq("#{chi.id[0, 8]}  paired with Claude\n")
      expect(link(chi.id)).to have_attributes(address: sock, peer_session: claude)
      expect(presence.waiting("claude", chi.id, state_dir: state_dir)).to be_nil
    end

    it "else pairs the one live session of this project, the peer session taken from the PeerHere at that address" do
      announce
      stdout.truncate(0)
      stdout.rewind
      chi = saved_session
      live_rows(chi)

      expect(pair_here).to eq(0)
      expect(link(chi.id).peer_session).to eq(claude)
    end

    it "else exits 1 with the candidates, or says there is no live chi session in this project" do
      one = saved_session(title: "One")
      two = saved_session(title: "Two")
      live_rows(one, two)
      expect(pair_here).to eq(1)
      expect(stderr.string).to eq("chi peer pair: 2 live chi sessions in this project: pair with one's id\n  " \
                                  "#{one.id[0, 8]}  idle  One\n  #{two.id[0, 8]}  idle  Two\n")

      stderr.truncate(0)
      stderr.rewind
      live_rows
      expect(pair_here).to eq(1)
      expect(stderr.string).to eq("chi peer pair: no live chi session in this project: start one, or pair with an id\n")
    end

    it "writes nothing while another pairing holds the one mark's claim (it is hidden then: no live fallback)" do
      chi = saved_session
      live_rows(chi)
      wait!(chi)
      claim = presence.claim("claude", chi.id, state_dir: state_dir)

      expect(pair_here).to eq(1)
      expect(stderr.string).to eq("chi peer pair: a Claude is pairing with chi #{chi.id[0, 8]} now: try again, or pair with its id\n")
      expect(link(chi.id)).to be_nil
      presence.release(claim)

      stderr.truncate(0)
      stderr.rewind
      allow(presence).to receive(:claim).and_return(nil) # the one mark's claim lost between marks and claim
      expect(pair_here).to eq(1)
      expect(stderr.string).to start_with("chi peer pair: a Claude is pairing with chi #{chi.id[0, 8]} now")
      expect(link(chi.id)).to be_nil
    end

    it "refuses the session paired with another Claude already, never replacing it; the same Claude pairs again" do
      chi = saved_session
      live_rows(chi)
      Samagotchi::PeerMailbox.pair(chi.id, "claude", address: socket("b"), from: "Claude Code in /w",
                                                     peer_session: "c1aude00-0000-4000-8000-000000000002", state_dir: state_dir)

      expect(pair_here("--peer-session", claude)).to eq(1)
      expect(stderr.string).to eq("chi peer pair: chi #{chi.id[0, 8]} is paired with another Claude already; " \
                                  "/claude unpair there first\n")
      expect(link(chi.id).peer_session).to eq("c1aude00-0000-4000-8000-000000000002")

      Samagotchi::PeerMailbox.pair(chi.id, "claude", address: socket("c"), from: "x", peer_session: claude, state_dir: state_dir)
      expect(pair_here("--peer-session", claude)).to eq(0)
      expect(link(chi.id).address).to eq(sock)
    end

    it "ends a pairing whose Claude is gone (its socket missing), says so on stderr, and pairs this Claude" do
      chi = saved_session
      live_rows(chi)
      old = "c1aude00-0000-4000-8000-000000000002"
      gone = File.join(root, "gone.sock")
      Samagotchi::PeerMailbox.pair(chi.id, "claude", address: gone, from: "x", peer_session: old, state_dir: state_dir)
      presence.paired!("claude", old, chi.id, state_dir: state_dir)

      expect(pair_here("--peer-session", claude)).to eq(0)
      expect(stdout.string).to eq("#{chi.id[0, 8]}  paired with Claude\n")
      expect(stderr.string).to eq("chi peer pair: the Claude chi #{chi.id[0, 8]} was paired with is gone (no inbox at #{gone}): " \
                                  "that pairing ended\n")
      expect(link(chi.id)).to have_attributes(address: sock, peer_session: claude)
      expect(presence.paired_sessions("claude", old, state_dir: state_dir)).to eq([])
    end

    it "keeps refusing over a Codex pairing (a thread id is never gone)" do
      chi = saved_session
      live_rows(chi)
      Samagotchi::PeerMailbox.pair(chi.id, "codex", address: "019a-old-thread", from: "x", state_dir: state_dir)
      code = Dir.chdir(project_dir) do
        Samagotchi::PeerCommand.new(%w[pair codex --here --address 019a-new-thread --from Codex], stdout: stdout, stderr: stderr,
                                                                                                  state_dir: state_dir, access: access).run
      end

      expect(code).to eq(1)
      expect(stderr.string).to include("is paired with another Codex already; /codex unpair there first")
      expect(Samagotchi::PeerMailbox.link(chi.id, "codex", state_dir: state_dir).address).to eq("019a-old-thread")
    end

    it "pairs the same Claude again after a /clear with no start hook (a new session id on the same socket)" do
      chi = saved_session
      live_rows(chi)
      Samagotchi::PeerMailbox.pair(chi.id, "claude", address: sock, from: "x", peer_session: "c1aude00-0000-4000-8000-000000000002",
                                                     state_dir: state_dir)

      expect(pair_here("--peer-session", claude)).to eq(0)
      expect(link(chi.id).peer_session).to eq(claude)
    end

    context "with a session of the project paired with this peer already (codex-peer's start hook)" do
      let(:thread) { "019a1b2c-3d4e-7f80-9abc-def012345678" }

      def codex_here(*extra)
        Dir.chdir(project_dir) do
          Samagotchi::PeerCommand.new(["pair", "codex", "--here", "--address", thread, "--from", "Codex in #{project_dir}", *extra],
                                      stdout: stdout, stderr: stderr, state_dir: state_dir, access: access).run
        end
      end

      it "says paired with it (:same, nothing written), with or without --peer-session, over two live sessions" do
        hooked = saved_session(title: "Hooked")
        other = saved_session(title: "Other")
        live_rows(hooked, other)
        access.peer_pair(hooked.id, "codex", address: thread, from: "Codex in #{project_dir}", peer_session: thread)
        before = File.read(File.join(Samagotchi::PeerMailbox.peer_dir(hooked.id, "codex", state_dir: state_dir), "link.json"))
        allow(access).to receive(:peer_pair).and_call_original

        expect(codex_here("--peer-session", thread)).to eq(0)
        expect(codex_here).to eq(0)

        expect(stdout.string).to eq("#{hooked.id[0, 8]}  paired with Codex\n" * 2)
        expect(stderr.string).to eq("")
        expect(access).not_to have_received(:peer_pair)
        expect(File.read(File.join(Samagotchi::PeerMailbox.peer_dir(hooked.id, "codex", state_dir: state_dir), "link.json"))).to eq(before)
        expect(Samagotchi::PeerMailbox.link(other.id, "codex", state_dir: state_dir)).to be_nil
      end

      it "never lets a stopped session's pairing win: the mark another session waits with pairs, else the one live one" do
        stopped = saved_session(title: "Stopped")
        waiting = saved_session(title: "Waiting")
        access.peer_pair(stopped.id, "codex", address: thread, from: "x", peer_session: thread)
        presence.wait!("codex", session: waiting.id, project: project, state_dir: state_dir)
        live_rows(waiting)

        expect(codex_here("--peer-session", thread)).to eq(0)
        expect(stdout.string).to eq("#{waiting.id[0, 8]}  paired with Codex\n")
        expect(presence.waiting("codex", waiting.id, state_dir: state_dir)).to be_nil

        stdout.truncate(0)
        stdout.rewind
        access.peer_unpair(waiting.id, "codex")
        expect(codex_here("--peer-session", thread)).to eq(0)
        expect(stdout.string).to eq("#{waiting.id[0, 8]}  paired with Codex\n")
        expect(Samagotchi::PeerMailbox.link(waiting.id, "codex", state_dir: state_dir).peer_session).to eq(thread)
      end

      it "pairs the same session again, keeping its peer session, when only its address changed" do
        hooked = saved_session
        live_rows(hooked)
        access.peer_pair(hooked.id, "codex", address: "019a1b2c-3d4e-7f80-9abc-000000000000", from: "x", peer_session: thread)

        expect(codex_here).to eq(1) # no --peer-session and another address: another Codex's pairing
        expect(codex_here("--peer-session", thread)).to eq(0)
        expect(Samagotchi::PeerMailbox.link(hooked.id, "codex", state_dir: state_dir)).to have_attributes(address: thread,
                                                                                                          peer_session: thread)
      end
    end

    it "takes no session id with --here, and needs --address" do
      expect(Samagotchi::PeerCommand.new(%w[pair claude abc --here --address x], stdout: stdout, stderr: stderr,
                                                                                    state_dir: state_dir, access: access).run).to eq(2)
      expect(Samagotchi::PeerCommand.new(%w[pair claude --here], stdout: stdout, stderr: stderr, state_dir: state_dir,
                                                                    access: access).run).to eq(2)
    end
  end

  describe "the pairing note" do
    def pair_here(*extra)
      Dir.chdir(project_dir) do
        Samagotchi::PeerCommand.new(["pair", "claude", "--here", "--address", sock, "--from", "Claude Code in #{project_dir}", *extra],
                                    stdout: stdout, stderr: stderr, state_dir: state_dir, access: access).run
      end
    end

    def live_rows(*sessions)
      rows = sessions.map do |s|
        instance_double(Samagotchi::SessionRow, id: s.id, cwd: project_dir, title: s.title, desc: "proj · #{s.title}",
                                                status: "idle", live: true)
      end
      allow(access).to receive(:summaries).with(hash_including(live: true)).and_return(rows)
    end

    def notes(id)
      dir = File.join(Samagotchi::Session.session_dir(id, state_dir: state_dir), "notes")
      return [] unless Dir.exist?(dir)

      Dir.children(dir).sort.filter_map { |name| JSON.parse(File.read(File.join(dir, name)))["text"] }
    end

    it "says a pairing that started, with the folder" do
      chi = saved_session
      wait!(chi)

      expect(pair_here("--peer-session", claude)).to eq(0)
      expect(notes(chi.id)).to eq(["Paired with a Claude Code session (folder #{project_dir}). claude_send reaches it; its answers arrive as notes."])
    end

    it "says the gone case, with the pair note and the gone note" do
      chi = saved_session
      live_rows(chi)
      old = "c1aude00-0000-4000-8000-000000000002"
      gone = File.join(root, "gone.sock")
      Samagotchi::PeerMailbox.pair(chi.id, "claude", address: gone, from: "x", peer_session: old, state_dir: state_dir)
      presence.paired!("claude", old, chi.id, state_dir: state_dir)

      expect(pair_here("--peer-session", claude)).to eq(0)
      expect(notes(chi.id)).to contain_exactly("No longer paired with Claude Code (its inbox is gone).", "Paired with a Claude Code session (folder #{project_dir}). claude_send reaches it; its answers arrive as notes.")
    end

    it "says a note when the start hook pairs a waiting session" do
      chi = saved_session(title: "Daily review")
      wait!(chi)

      expect(announce).to eq(0)
      expect(notes(chi.id)).to eq(["Paired with a Claude Code session (folder #{project_dir}). claude_send reaches it; its answers arrive as notes."])
    end
  end

  it "pair ID --peer-session writes the peer session into the link" do
    chi = saved_session
    Samagotchi::PeerCommand.new(["pair", "claude", chi.id, "--address", sock, "--peer-session", claude], stdout: stdout,
                                                                                                         stderr: stderr, state_dir: state_dir, access: access).run
    expect(link(chi.id).peer_session).to eq(claude)
  end

  it "unpair of a session that only waited says the wait ended (exit 0)" do
    chi = saved_session
    wait!(chi)

    expect(Samagotchi::PeerCommand.new(["unpair", "claude", chi.id], stdout: stdout, stderr: stderr, state_dir: state_dir,
                                                                     access: access).run).to eq(0)
    expect(stdout.string).to eq("#{chi.id[0, 8]}  stopped waiting for Claude\n")
  end
end
