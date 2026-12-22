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

    it "shows one of another project, and reads kitty's windows once for the card" do
      kitty_window(Process.pid, "✳ Coordinator")
      far = claude(1, cwd: File.join(tmpdir, "other").tap { |d| FileUtils.mkdir_p(d) })
      claude(2, pid: Process.ppid)
      claude(3, pid: Process.ppid)
      run("/claude")

      log = File.join(tmpdir, "kitty.log")
      expect(File.readlines(log).size).to eq(1)
      expect(cards.last[:rows].last).to eq(title: "Coordinator", sub: "#{tilde(File.join(tmpdir, "other"))} · started 2 min ago")
      expect(cards.last[:actions]).to include({ label: "Show", command: "/claude show #{far.session[0, 8]}", row: 3 })
      expect(run("/claude show #{far.session[0, 8]}", typed: true)).to be_nil
      expect(JSON.parse(File.readlines(log).last)["argv"]).to include("focus-window")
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

  describe "Claudes of other projects" do
    let(:other_dir) { File.join(tmpdir, "other").tap { |d| FileUtils.mkdir_p(d) } }
    let(:heading) { { title: "", sub: "In other projects" } }

    def other(n, **) = claude(n, cwd: other_dir, **)

    def notes
      dir = File.join(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), "notes")
      return [] unless Dir.exist?(dir)

      Dir.children(dir).sort.filter_map { |name| JSON.parse(File.read(File.join(dir, name)))["text"] }
    end

    it "lists them under a quiet heading when none is here, Wait and Start on the first row" do
      far = other(1)
      run("/claude")

      expect(cards.last).to include(title: "Claude", rows: [{ title: "No Claude Code session is open in this project",
                                                              sub: "Start one yourself and it pairs, or let chi open one in kitty." },
                                                            heading, { title: tilde(other_dir), sub: "started 2 min ago" }])
      expect(cards.last[:actions]).to eq([{ label: "Wait for one", command: "/claude pair", row: 0, primary: true },
                                          { label: "Start one in kitty", command: "/claude start", row: 0 },
                                          { label: "Pair", command: "/claude pair #{far.session[0, 8]}", row: 2 },
                                          { label: "Install skill", command: "/claude install-skill" }])
    end

    it "lists them after the ones here, whose card stays as it was above them" do
      far = other(1)
      near = claude(2)
      run("/claude")

      expect(cards.last).to include(title: "Claude Code sessions here", body: "")
      expect(cards.last[:rows]).to eq([{ title: tilde(tmpdir), sub: "started 2 min ago" }, heading,
                                       { title: tilde(other_dir), sub: "started 2 min ago" }])
      expect(cards.last[:actions].first(2)).to eq([{ label: "Pair", command: "/claude pair #{near.session[0, 8]}", row: 0, primary: true },
                                                   { label: "Pair", command: "/claude pair #{far.session[0, 8]}", row: 2 }])
    end

    it "lists them while it waits, this project's own before them" do
      other(1)
      claude(2)
      presence.wait!("claude", session: session.id, project: project, state_dir: state_dir, now: now - 125)
      run("/claude")

      expect(cards.last).to include(title: "Claude")
      expect(cards.last[:rows]).to eq([{ title: "Waiting for a Claude Code session",
                                         sub: "Start one in this project and it pairs on its own · 8 min left" },
                                       { title: tilde(tmpdir), sub: "started 2 min ago" }, heading,
                                       { title: tilde(other_dir), sub: "started 2 min ago" }])
      expect(cards.last[:actions].map { |action| action.values_at(:label, :row) })
        .to eq([["Cancel", 0], ["Pair", 1], ["Pair", 3], ["Install skill", nil]])
    end

    it "keeps the waiting card as it was with none elsewhere, one here or not" do
      claude(1)
      presence.wait!("claude", session: session.id, project: project, state_dir: state_dir, now: now - 125)
      run("/claude")

      expect(cards.last[:rows].size).to eq(1)
    end

    it "with /claude pair and none here: waits, says so and draws the status card with them" do
      other(1)

      expect(run("/claude pair")).to eq("waiting for a Claude Code session: start one in this project (10 min)")
      expect(link).to be_nil
      expect(mark).not_to be_nil
      expect(cards.last).to include(id: "claude", rows: [include(title: "Waiting for a Claude Code session"), heading,
                                                         include(title: tilde(other_dir))])
    end

    it "with /claude pair and one here: pairs that one at once" do
      other(1)
      near = claude(2)

      expect(run("/claude pair")).to start_with("paired with Claude Code in #{tilde(tmpdir)}")
      expect(link.peer_session).to eq(near.session)
      expect(cards).to eq([])
    end

    it "with /claude pair and several here: the wait's row stays with the ones here, before them" do
      other(1)
      claude(2)
      claude(3)
      run("/claude pair")

      expect(cards.last[:rows].map { |row| row[:sub] })
        .to eq(["started 2 min ago", "started 2 min ago", "Or say \"pair with chi\" in the Claude you mean · waiting 10 min",
                "In other projects", "started 2 min ago"])
      expect(cards.last[:actions].map { |action| action.values_at(:label, :row) }).to eq([["Pair", 0], ["Pair", 1], ["Cancel", 2], ["Pair", 4]])
    end

    it "never draws more than 8 rows, and counts the rest in the heading" do
      (1..9).each { |n| other(n, started: now - (3600 * (10 - n))) }
      run("/claude")

      expect(cards.last[:rows].size).to eq(8)
      expect(cards.last[:rows][1]).to eq(title: "", sub: "In other projects · 3 more not listed")
    end

    it "gives this project's Claudes the rows, only counting the others when none is left for them" do
      (1..7).each { |n| claude(n) }
      (8..9).each { |n| other(n) }
      run("/claude")
      expect(cards.last[:rows].size).to eq(7)
      expect(cards.last[:body]).to eq("In other projects: 2 not listed")

      run("/claude pair")
      expect(cards.last[:rows].size).to eq(8)
      expect(cards.last[:body]).to eq("In other projects: 2 not listed")
    end

    it "pairs one on the user's own tap, and says in the note it works in another project" do
      far = other(1)

      expect(run("/claude pair #{far.session[0, 8]}", typed: true)).to eq("paired with Claude Code in #{tilde(other_dir)}: chi sends to it now")
      expect(link).to have_attributes(address: far.address, peer_session: far.session)
      expect(notes).to eq(["Paired with a Claude Code session in another project (folder #{tilde(other_dir)}): give full paths. " \
                           "claude_send reaches it; its answers arrive as notes."])
    end

    it "refuses to pair one that nobody tapped or typed (an agent's chi send), and leaves the wait" do
      far = other(1)
      run("/claude pair")

      expect(run("/claude pair #{far.session[0, 8]}")).to eq("/claude pair: that Claude Code session is open in another project, so it pairs only " \
                                                             "when you tap it or type it")
      expect(link).to be_nil
      expect(mark).not_to be_nil
    end

    it "refuses an id that matches two sessions here, never looking elsewhere for it" do
      claude(1)
      claude(2)
      other(3)

      expect(run("/claude pair c1aude0", typed: true)).to eq("/claude pair: no Claude Code session c1aude0 here (it ended?): /claude pair lists them")
      expect(link).to be_nil
    end

    it "takes the one here when the id matches one here and one elsewhere" do
      other(1)
      near = claude(2)

      expect(run("/claude pair c1aude0", typed: true)).to start_with("paired with Claude Code in #{tilde(tmpdir)}")
      expect(link.peer_session).to eq(near.session)
    end

    it "pairs one Claude with two chi sessions of two projects, neither ending the other" do
      far = other(1)
      theirs = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: other_dir)
                                  .tap { |s| s.save(state_dir: state_dir) }
      Samagotchi::SessionAccess::Local.new(state_dir: state_dir)
                                      .peer_pair(theirs.id, "claude", address: far.address, from: "x", peer_session: far.session)
      run("/claude pair #{far.session[0, 8]}", typed: true)

      expect(link.peer_session).to eq(far.session)
      expect(Samagotchi::PeerMailbox.link(theirs.id, "claude", state_dir: state_dir).peer_session).to eq(far.session)
      expect(presence.paired_sessions("claude", far.session, state_dir: state_dir)).to contain_exactly(session.id, theirs.id)
    end

    it "lists none for a session whose project can't be told" do
      other(1)
      allow(Samagotchi::MemoryPaths).to receive(:project_key).and_raise(Samagotchi::MemoryPaths::ProjectIdConflict, "x")
      run("/claude")

      expect(cards.last[:rows]).to eq([{ title: "No Claude Code session is open in this project",
                                         sub: "Start one yourself and it pairs, or let chi open one in kitty." }])
    end

    describe "a send" do
      # The Claude's inbox (its server is +servers+'s last): what one send posted.
      def posted(&)
        yield
        conn = servers.last.accept
        JSON.parse(conn.read).dig("message", "content")
      ensure
        conn&.close
      end

      it "names chi's folder under the ref line, only to a Claude of another project" do
        far = other(1)
        bundle.pair_peer("claude", address: far.address)
        text = posted { bundle.tool("claude_send", kind: "validate", title: "Step", text: "check lib/a.rb") }

        expect(text).to match(%r{\Achi #{session.id[0, 8]} · validate · Step\nref: s-\h{6}\nfolder: #{Regexp.escape(tmpdir)}\ncheck lib/a.rb\z})
      end

      it "keeps its bytes to a Claude of this project, and to one that isn't listed" do
        near = claude(1)
        bundle.pair_peer("claude", address: near.address)
        text = posted { bundle.tool("claude_send", kind: "validate", title: "Step", text: "check") }
        expect(text).to match(/\nref: s-\h{6}\ncheck\z/)

        presence.here("claude", state_dir: state_dir).each { |entry| FileUtils.rm_f(File.join(presence.peer_dir("claude", state_dir: state_dir), "#{entry.session}.json")) }
        text = posted { bundle.tool("claude_send", kind: "validate", title: "Step", text: "check") }
        expect(text).to match(/\nref: s-\h{6}\ncheck\z/)
      end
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
