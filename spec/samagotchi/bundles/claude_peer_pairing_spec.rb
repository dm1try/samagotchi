# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "samagotchi/testing/rspec"
require "samagotchi/peer_presence"
require "samagotchi/session_access/local"
require "samagotchi/memory_paths"

# /claude pair, /claude pair <id8>, /claude show <id8>, /claude unpair and /claude alone when unpaired: pairing from
# chi's side with the Claude Code sessions that announced themselves here (PeerPresence, chi peer announce), no id
# copied. The Claudes are UNIXServers in a tmpdir with this process's pid; kitty is spec/fixtures/desktop/fake_kitty.
# Design: peer-handshake mock-up v6, scenes 1 to 4.
RSpec.describe "claude-peer pairing from chi", :bundle do
  # Short and real: a socket path has a ~104-byte limit, and the project key is the path's.
  let(:tmpdir) { File.realpath(Dir.mktmpdir("cq", "/tmp")) }
  let(:state_home) { File.dirname(sandbox.state_dir) }
  let(:state_dir) { File.join(state_home, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:bundle) { shipped_bundle("claude-peer", host: { session_id: session.id, cwd: tmpdir, state_dir: state_dir }) }
  let(:presence) { Samagotchi::PeerPresence }
  let(:project) { Samagotchi::MemoryPaths.project_key(tmpdir) }
  let(:servers) { [] }
  let(:now) { Time.now.utc }
  # kitty: off unless an example sets the canned windows (kitty.listen_on unset: no Show).
  let(:listen_on) { nil }
  let(:ls_dir) { File.join(tmpdir, "ls").tap { |d| FileUtils.mkdir_p(d) } }
  let(:fake_kitty) { File.expand_path("../../fixtures/desktop/fake_kitty", __dir__) }

  before do
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("kitty.listen_on").and_return(listen_on)
    allow(Samagotchi::Config).to receive(:get).with("kitty.binary").and_return(fake_kitty)
    stub_const("ENV", ENV.to_h.merge("FAKE_KITTY_LS" => ls_dir, "FAKE_KITTY_LOG" => File.join(tmpdir, "kitty.log")))
  end

  after do
    servers.each(&:close)
    FileUtils.rm_rf(tmpdir)
  end

  def cards = bundle.cards

  # A Claude Code session here: its socket listening, this process's pid, +cwd+ (the project's by default).
  def claude(n, cwd: tmpdir, started: now - 120, pid: Process.pid)
    path = File.join(tmpdir, "c#{n}.sock")
    servers << UNIXServer.new(path)
    entry = presence::PeerHere.new(peer: "claude", session: "c1aude0#{n}-0000-4000-8000-00000000000#{n}", address: path,
                                   cwd: cwd, project: Samagotchi::MemoryPaths.project_key(cwd), pid: pid,
                                   at: started.iso8601)
    presence.announce!(entry, state_dir: state_dir)
    entry
  end

  def link = Samagotchi::PeerMailbox.link(session.id, "claude", state_dir: state_dir)
  def mark = presence.waiting("claude", session.id, state_dir: state_dir)
  def run(line, typed: false) = bundle.command(line, user_typed: typed)

  describe "/claude pair" do
    it "pairs at once with the one Claude here (no list, no mark), naming the session it paired from chi" do
      one = claude(1)

      expect(run("/claude pair")).to eq("paired with Claude Code in #{tilde(tmpdir)}: chi sends to it now")
      expect(link).to have_attributes(address: one.address, peer_session: one.session,
                                      from: "Claude Code in #{tmpdir} (paired from chi)")
      expect(mark).to be_nil
      expect(cards).to eq([])
    end

    it "with none here, waits for one: the next Claude that starts in this project pairs on its own" do
      expect(run("/claude pair")).to eq("waiting for a Claude Code session: start one in this project (10 min)")
      expect(mark).to have_attributes(session: session.id, project: project, app: "Claude Code")
      expect(link).to be_nil
    end

    it "with several, waits and lists them: a row per Claude, Show and Pair by its id8, and the wait's Cancel" do
      a = claude(1, started: now - (3 * 3600))
      b = claude(2, started: now - (40 * 60))

      expect(run("/claude pair")).to be_nil

      expect(mark).not_to be_nil
      card = cards.last
      expect(card).to include(title: "Claude Code sessions here", source: "claude-peer")
      expect(card[:rows]).to eq([{ title: tilde(tmpdir), sub: "started 3 h ago" }, { title: tilde(tmpdir), sub: "started 40 min ago" },
                                 { title: "", sub: "Or say \"pair with chi\" in the Claude you mean · waiting 10 min" }])
      expect(card[:actions]).to eq([{ label: "Pair", command: "/claude pair #{a.session[0, 8]}", row: 0 },
                                    { label: "Pair", command: "/claude pair #{b.session[0, 8]}", row: 1 },
                                    { label: "Cancel", command: "/claude unpair", row: 2 }])
    end

    it "refuses on a session already paired, with the pairing and how to unpair" do
      live = File.join(tmpdir, "live.sock")
      servers << UNIXServer.new(live)
      bundle.pair_peer("claude", address: live, from: "Claude Code in /w")

      expect(run("/claude pair")).to eq("/claude pair: paired already, with Claude Code in /w; unpair first " \
                                        "(/claude unpair, or the chip's Unpair)")
      expect(mark).to be_nil
    end

    it "ends a pairing whose Claude is gone (its socket missing), says so, and pairs the one here" do
      gone = File.join(tmpdir, "gone.sock")
      bundle.pair_peer("claude", address: gone, from: "Claude Code in /w")
      one = claude(1)

      expect(run("/claude pair")).to eq("the paired Claude Code session was gone (no inbox at #{gone}), so its pairing " \
                                        "ended; paired with Claude Code in #{tilde(tmpdir)}: chi sends to it now")
      expect(link).to have_attributes(address: one.address, peer_session: one.session)
    end

    it "with that gone pairing and none here, ends it and waits" do
      bundle.pair_peer("claude", address: File.join(tmpdir, "gone.sock"), from: "Claude Code in /w")

      expect(run("/claude pair")).to end_with("so its pairing ended; waiting for a Claude Code session: start one in this project (10 min)")
      expect(link).to be_nil
      expect(mark).not_to be_nil
    end

    it "keeps a pairing with no address (answers only): it isn't gone, it refuses" do
      bundle.pair_peer("claude", address: "", from: "Claude Code in /w")

      expect(run("/claude pair")).to start_with("/claude pair: paired already")
    end

    it "never lists a dead Claude, and removes it" do
      gone = claude(1, pid: (2**22) + 4321)

      expect(run("/claude pair")).to start_with("waiting for a Claude Code session")
      expect(presence.find("claude", gone.session, state_dir: state_dir)).to be_nil
    end
  end

  describe "a row's Pair: /claude pair <id8>" do
    it "claims the wait, then pairs that Claude; the wait is over" do
      claude(1)
      two = claude(2)
      run("/claude pair")

      expect(run("/claude pair #{two.session[0, 8]}")).to eq("paired with Claude Code in #{tilde(tmpdir)}: chi sends to it now")
      expect(link.peer_session).to eq(two.session)
      expect(mark).to be_nil
    end

    it "writes nothing when another Claude paired first, and says which" do
      one = claude(1)
      two = claude(2)
      run("/claude pair")
      claim = presence.claim("claude", session.id, state_dir: state_dir)
      Samagotchi::SessionAccess::Local.new(state_dir: state_dir)
                                      .peer_pair(session.id, "claude", address: one.address, from: "x", peer_session: one.session)

      expect(run("/claude pair #{two.session[0, 8]}")).to eq("/claude pair: a Claude just paired: #{one.session[0, 8]}")
      expect(link.peer_session).to eq(one.session)
      presence.release(claim)
    end

    it "ends a pairing whose Claude is gone before it pairs the row's, and says so" do
      claude(1)
      two = claude(2)
      gone = File.join(tmpdir, "gone.sock")
      bundle.pair_peer("claude", address: gone, from: "Claude Code in /w")

      expect(run("/claude pair #{two.session[0, 8]}")).to eq("the paired Claude Code session was gone (no inbox at #{gone}), so its " \
                                                              "pairing ended; paired with Claude Code in #{tilde(tmpdir)}: chi sends to it now")
      expect(link.peer_session).to eq(two.session)
    end

    it "writes nothing while another pairing holds the wait's claim (an announce between its claim and its pair)" do
      run("/claude pair")
      one = claude(1)
      claude(2)
      claim = presence.claim("claude", session.id, state_dir: state_dir)
      refusal = "/claude pair: a Claude Code session is pairing with this session now: /claude shows which"

      expect(run("/claude pair #{one.session[0, 8]}")).to eq(refusal)
      expect(link).to be_nil
      presence.release(claim)
      expect(mark).not_to be_nil
    end

    it "with the one Claude here, writes nothing either while a claim is held" do
      run("/claude pair")
      claude(1)
      claim = presence.claim("claude", session.id, state_dir: state_dir)

      expect(run("/claude pair")).to eq("/claude pair: a Claude Code session is pairing with this session now: /claude shows which")
      expect(link).to be_nil
      presence.release(claim)
    end

    it "pairs anyway when the wait had ended, and says so" do
      claude(1)
      two = claude(2)
      presence.wait!("claude", session: session.id, project: project, state_dir: state_dir, now: now - 700)

      expect(run("/claude pair #{two.session[0, 8]}")).to eq("the wait had ended; paired with Claude Code in #{tilde(tmpdir)}")
      expect(link.peer_session).to eq(two.session)
    end

    it "says a Claude that left isn't here" do
      expect(run("/claude pair c1aude09")).to eq("/claude pair: no Claude Code session c1aude09 here (it ended?): /claude pair lists them")
    end
  end

  describe "with kitty" do
    let(:sock_dir) { File.join(tmpdir, "k").tap { |d| FileUtils.mkdir_p(d) } }
    let(:listen_on) { "unix:#{sock_dir}/kitty" }

    # One kitty: window 4 runs the Claude whose pid is +pid+, titled +title+.
    def kitty_window(pid, title)
      UNIXServer.new(File.join(sock_dir, "kitty-1")).close
      window = { "id" => 4, "title" => title, "cwd" => tmpdir, "pid" => 1,
                 "foreground_processes" => [{ "cmdline" => ["claude"], "pid" => pid }] }
      File.write(File.join(ls_dir, "kitty-1.json"), JSON.generate([{ "id" => 1, "tabs" => [{ "windows" => [window] }] }]))
    end

    it "leads each row with its kitty window's title, folder and age after it, with Show" do
      kitty_window(Process.pid, "✳ Daily review")
      a = claude(1)
      claude(2, pid: Process.ppid)
      run("/claude pair")

      expect(cards.last[:rows].first).to eq(title: "Daily review", sub: "#{tilde(tmpdir)} · started 2 min ago")
      expect(cards.last[:actions].first(2)).to eq([{ label: "Show", command: "/claude show #{a.session[0, 8]}", row: 0 },
                                                   { label: "Pair", command: "/claude pair #{a.session[0, 8]}", row: 0 }])
    end

    it "leads with the folder when the window's title is only the app's name (a Claude with no session title yet)" do
      kitty_window(Process.pid, "✳ Claude Code")
      claude(1)
      claude(2, pid: Process.ppid)
      run("/claude pair")

      expect(cards.last[:rows].first).to eq(title: tilde(tmpdir), sub: "started 2 min ago")
    end

    it "gives the one Claude here Pair alone, solid, in /claude's card (scene 1: one action)" do
      kitty_window(Process.pid, "✳ Daily review")
      a = claude(1)
      run("/claude")

      expect(cards.last[:rows]).to eq([{ title: "Daily review", sub: "#{tilde(tmpdir)} · started 2 min ago" }])
      expect(cards.last[:actions]).to eq([{ label: "Pair", command: "/claude pair #{a.session[0, 8]}", row: 0, primary: true },
                                          { label: "Install skill", command: "/claude install-skill" }])
    end

    it "shows a row's window only when the user typed or tapped it, never from a tool or chi send" do
      kitty_window(Process.pid, "✳ Daily review")
      a = claude(1)

      expect(run("/claude show #{a.session[0, 8]}")).to eq("/claude show: Show brings a window to the front, so it runs " \
                                                           "only when you tap it or type it")
      expect(run("/claude show #{a.session[0, 8]}", typed: true)).to be_nil
      log = File.readlines(File.join(tmpdir, "kitty.log")).map { |line| JSON.parse(line)["argv"] }
      expect(log.last).to eq(["@", "--to", "unix:#{sock_dir}/kitty-1", "focus-window", "--match", "id:4"])
    end
  end

  it "says once that a wait ran out, as the bundle's line (between turns; no turn, nothing in the history)" do
    bundle.fire(:peer_wait_ended, peer: "claude", session_id: session.id, minutes: 10)
    bundle.fire(:peer_wait_ended, peer: "codex", session_id: session.id, minutes: 10)

    expect(bundle.notices.map(&:text)).to eq(["No Claude Code session came in 10 min; /claude pair to wait again."])
  end

  describe "the pairing note" do
    def notes
      dir = File.join(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), "notes")
      return [] unless Dir.exist?(dir)

      Dir.children(dir).sort.filter_map { |name| JSON.parse(File.read(File.join(dir, name)))["text"] }
    end

    it "says a pairing that starts, with the folder" do
      claude(1)

      expect(run("/claude pair")).to include("paired with Claude Code in")
      expect(notes).to eq(["Paired with a Claude Code session (folder #{tilde(tmpdir)}). claude_send reaches it; its answers arrive as notes."])
    end

    it "says an unpair, and nothing more when nothing was paired" do
      bundle.pair_peer("claude", address: "/tmp/x.sock")
      run("/claude unpair")
      expect(notes).to eq(["No longer paired with Claude Code (unpaired)."])

      run("/claude unpair")
      expect(notes.size).to eq(1)
    end

    it "says the gone case, with the gone note and the new pairing's" do
      gone = File.join(tmpdir, "gone.sock")
      bundle.pair_peer("claude", address: gone, from: "Claude Code in /w")
      claude(1)

      expect(run("/claude pair")).to include("so its pairing ended; paired with Claude Code in")
      expect(notes).to eq(["No longer paired with Claude Code (its inbox is gone).",
                           "Paired with a Claude Code session (folder #{tilde(tmpdir)}). claude_send reaches it; its answers arrive as notes."])
    end
  end

  describe "/claude unpair" do
    it "ends the pairing; with only a wait, ends the wait" do
      run("/claude pair")
      expect(run("/claude unpair")).to eq("stopped waiting for a Claude Code session")
      expect(mark).to be_nil

      bundle.pair_peer("claude", address: "/tmp/x.sock")
      expect(run("/claude unpair")).to eq("unpaired from Claude (its messages stay)")
      expect(run("/claude unpair")).to eq("/claude unpair: not paired")
    end
  end

  describe "/claude alone, not paired" do
    it "lists the one Claude here with Pair (scene 1)" do
      a = claude(1)
      run("/claude")

      expect(cards.last).to include(title: "Claude Code sessions here", rows: [{ title: tilde(tmpdir), sub: "started 2 min ago" }])
      expect(cards.last[:actions].first).to eq(label: "Pair", command: "/claude pair #{a.session[0, 8]}", row: 0, primary: true)
      expect(mark).to be_nil
    end

    it "says none is open, with Wait for one and Start one in kitty (scene 3)" do
      run("/claude")

      expect(cards.last).to include(title: "Claude", rows: [{ title: "No Claude Code session is open in this project",
                                                              sub: "Start one yourself and it pairs, or let chi open one in kitty." }])
      expect(cards.last[:actions].first(2)).to eq([{ label: "Wait for one", command: "/claude pair", primary: true },
                                                   { label: "Start one in kitty", command: "/claude start" }])
    end

    it "says it waits, with the minutes left and Cancel (scene 4)" do
      presence.wait!("claude", session: session.id, project: project, state_dir: state_dir, now: now - 125)
      run("/claude")

      expect(cards.last).to include(title: "Claude", rows: [{ title: "Waiting for a Claude Code session",
                                                              sub: "Start one in this project and it pairs on its own · 8 min left" }])
      expect(cards.last[:actions].first).to eq(label: "Cancel", command: "/claude unpair", row: 0)
    end
  end

  def tilde(path) = Samagotchi::Paths.tilde(path)
end
