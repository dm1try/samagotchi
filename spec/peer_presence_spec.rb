# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "samagotchi/peer_presence"

# PeerPresence: the peers that announced themselves (<state>/mailbox/.here/<peer>/), the sessions that wait for one
# (waiting/), and which chi sessions each peer session paired (paired/). docs/internals/peers.md.
RSpec.describe "PeerPresence" do
  let(:presence) { Samagotchi::PeerPresence }
  # A short root: a socket path has a ~104-byte limit.
  let(:root) { Dir.mktmpdir("pp", "/tmp") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:now) { Time.utc(2026, 11, 29, 12, 0, 0) }
  let(:servers) { [] }

  before { FileUtils.mkdir_p(state_dir) }

  after do
    servers.each(&:close)
    FileUtils.remove_entry(root)
  end

  # A live socket at +name+ in the root.
  def socket(name = "a")
    path = File.join(root, "#{name}.sock")
    servers << UNIXServer.new(path)
    path
  end

  def here(session = "c1aude00-0000-4000-8000-000000000001", address: socket, pid: Process.pid, project: "proj_1",
           cwd: "/p/proj", at: now)
    presence::PeerHere.new(peer: "claude", session: session, address: address, cwd: cwd, project: project, pid: pid,
                           at: at.utc.iso8601)
  end

  def dir(*parts) = File.join(root, "samagotchi", "mailbox", ".here", "claude", *parts)

  it "keeps a Claude that announced itself in .here/<peer>/<its session id>.json, inside the mailbox root" do
    entry = here
    presence.announce!(entry, state_dir: state_dir)

    expect(JSON.parse(File.read(dir("#{entry.session}.json")))).to eq(entry.to_h)
    expect(presence.here("claude", state_dir: state_dir)).to eq([entry])
    expect(presence.find("claude", entry.session, state_dir: state_dir)).to eq(entry)
  end

  it "lists only live ones (its pid alive, its socket there) of the project asked, and removes a dead one" do
    live = here
    gone_pid = here("c1aude00-0000-4000-8000-000000000002", address: socket("b"), pid: (2**22) + 12_345)
    no_socket = here("c1aude00-0000-4000-8000-000000000003", address: File.join(root, "missing.sock"))
    other = here("c1aude00-0000-4000-8000-000000000004", address: socket("c"), project: "other_2")
    [live, gone_pid, no_socket, other].each { |entry| presence.announce!(entry, state_dir: state_dir) }

    expect(presence.here("claude", project: "proj_1", state_dir: state_dir)).to eq([live])
    expect(Dir.children(dir).grep(/\.json\z/)).to contain_exactly("#{live.session}.json", "#{other.session}.json")
  end

  describe "another project" do
    def folder(name) = File.join(root, name).tap { |path| FileUtils.mkdir_p(path) }

    def link(address: nil, peer_session: nil)
      Samagotchi::PeerMailbox::PeerLink.new(peer: "claude", address: address, paired_at: nil, from: nil, peer_session: peer_session)
    end

    # The +n+th Claude, listed.
    def far(n = 1, cwd: folder("far"), project: "far_1")
      here("c1aude00-0000-4000-8000-00000000000#{n}", address: socket("s#{n}"), cwd: cwd, project: project)
        .tap { |entry| presence.announce!(entry, state_dir: state_dir) }
    end

    def paired(link, cwd: folder("mine")) = presence.paired_elsewhere("claude", link, cwd: cwd, state_dir: state_dir)

    it "finds the paired peer's entry by its address, else by its peer session" do
      entry = far
      expect(paired(link(address: entry.address))).to eq(entry)
      expect(paired(link(address: "/old.sock", peer_session: entry.session))).to eq(entry)
      expect(paired(link(address: "/old.sock"))).to be_nil
      expect(paired(nil)).to be_nil
    end

    it "is none in the same project, in the same folder under another key, or with a project that can't be told" do
      mine = folder("mine")
      File.symlink(mine, File.join(root, "alias"))
      same = far(cwd: folder("mine/sub"), project: Samagotchi::MemoryPaths.project_key(mine))
      expect(paired(link(address: same.address))).to be_nil

      before_init = far(2, cwd: File.join(root, "alias"))
      expect(paired(link(address: before_init.address))).to be_nil

      unknown = far(3, project: nil)
      expect(paired(link(address: unknown.address))).to be_nil
      expect(paired(link(address: unknown.address), cwd: nil)).to be_nil

      allow(Samagotchi::MemoryPaths).to receive(:project_key).and_raise(Samagotchi::MemoryPaths::ProjectIdConflict, "x")
      known = far(4)
      expect(paired(link(address: known.address))).to be_nil
    end
  end

  it "skips a file it can't trust: a bad name, a link, too big, not JSON, another peer's or session's" do
    entry = here
    presence.announce!(entry, state_dir: state_dir)
    File.write(dir("not an id.json"), "{}")
    File.symlink(dir("#{entry.session}.json"), dir("c1aude00-0000-4000-8000-00000000000a.json"))
    File.write(dir("c1aude00-0000-4000-8000-00000000000b.json"), "x" * 9000)
    File.write(dir("c1aude00-0000-4000-8000-00000000000c.json"), "nope")
    File.write(dir("c1aude00-0000-4000-8000-00000000000d.json"), JSON.generate(entry.to_h))

    expect(presence.here("claude", state_dir: state_dir).map(&:session)).to eq([entry.session])
  end

  it "supersedes a live entry with the same socket under another session (a /clear), moving its pairings" do
    old = here("c1aude00-0000-4000-8000-000000000001")
    presence.announce!(old, state_dir: state_dir)
    presence.paired!("claude", old.session, "chi-0001", state_dir: state_dir)
    fresh = here("c1aude00-0000-4000-8000-000000000009", address: old.address)

    superseded = presence.announce!(fresh, state_dir: state_dir)

    expect(superseded).to eq([old.session])
    expect(presence.here("claude", state_dir: state_dir)).to eq([fresh])
    expect(presence.paired_sessions("claude", fresh.session, state_dir: state_dir)).to eq(["chi-0001"])
    expect(presence.paired_sessions("claude", old.session, state_dir: state_dir)).to eq([])
  end

  it "marks a session waiting for a peer, for 10 minutes; a mark in the future or unparsable is stale" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)

    mark = presence.waiting("claude", "chi-0001", state_dir: state_dir)
    expect(mark).to have_attributes(session: "chi-0001", project: "proj_1", at: now.utc.iso8601)
    expect(mark.until_at).to eq(now + 600)
    expect(mark.stale?(now + 599)).to be(false)
    expect(mark.stale?(now + 600)).to be(true)
    expect(mark.stale?(now - 60)).to be(true)
    expect(presence::PeerWaiting.new(session: "x", project: "p", at: "soon").stale?(now)).to be(true)
  end

  it "keeps the peer's app on a wait mark (chi web's waiting chip), none when not given or not a short String" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", app: "Claude Code", state_dir: state_dir, now: now)
    presence.wait!("codex", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)

    expect(presence.waiting("claude", "chi-0001", state_dir: state_dir).app).to eq("Claude Code")
    expect(JSON.parse(File.read(dir("waiting", "chi-0001.json")))).to include("app" => "Claude Code")
    expect(presence.waiting("codex", "chi-0001", state_dir: state_dir).app).to be_nil
    expect(JSON.parse(File.read(dir("waiting", "chi-0001.json").sub("/claude/", "/codex/"))).keys)
      .to eq(%w[session project at])
    # Any peer can write the folder: a non-String or oversize app is none; an older mark (no app) reads.
    [42, "", "x" * 61].each do |bad|
      expect(presence::PeerWaiting.from_h("session" => "chi-0001", "project" => "p", "at" => "t", "app" => bad).app).to be_nil
    end
    expect(presence::PeerWaiting.from_h("session" => "chi-0001", "project" => "p", "at" => "t", "app" => "x" * 60).app)
      .to eq("x" * 60)
    expect(presence::PeerWaiting.from_h("session" => "chi-0001", "project" => "p", "at" => "t"))
      .to have_attributes(session: "chi-0001", app: nil)
    # A start's take-back still matches the mark it wrote (drop_wait compares the whole mark).
    mark = presence.waiting("claude", "chi-0001", state_dir: state_dir)
    expect(presence.drop_wait("claude", "chi-0001", mark, state_dir: state_dir)).to be(true)
  end

  it "lists the fresh marks of a project; a stale one is left where it is (only its worker removes it)" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    presence.wait!("claude", session: "chi-0002", project: "proj_1", state_dir: state_dir, now: now - 700)
    presence.wait!("claude", session: "chi-0003", project: "other_2", state_dir: state_dir, now: now)

    expect(presence.marks("claude", project: "proj_1", state_dir: state_dir, now: now).map(&:session)).to eq(["chi-0001"])
    expect(File.exist?(dir("waiting", "chi-0002.json"))).to be(true)
    expect(presence.session_marks("chi-0002", state_dir: state_dir).map { |peer, mark| [peer, mark.session] })
      .to eq([%w[claude chi-0002]])
  end

  it "ignores an entry whose socket is named for another pid (<pid>.sock, Claude Code's): a forger can't borrow a window" do
    own = here(address: socket(Process.pid.to_s))
    borrowed = here("c1aude00-0000-4000-8000-000000000002", address: socket((Process.pid + 1).to_s))

    expect(presence.live?(own)).to be(true)
    expect(presence.live?(borrowed)).to be(false)
    expect(presence.live?(here("c1aude00-0000-4000-8000-000000000003", address: socket("named")))).to be(true)
  end

  it "takes an archived session's wait for a stale one: no mark of the project pairs it" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    presence.wait!("claude", session: "chi-0002", project: "proj_1", state_dir: state_dir, now: now)
    FileUtils.mkdir_p(File.join(state_dir, "chi-0002"))
    File.write(File.join(state_dir, "chi-0002", "archived"), JSON.generate("archived_at" => now.iso8601))

    expect(presence.marks("claude", project: "proj_1", state_dir: state_dir, now: now).map(&:session)).to eq(["chi-0001"])
  end

  it "claims a mark once (an atomic rename), gives a refused one back, and refuses a stale one" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)

    claim = presence.claim("claude", "chi-0001", state_dir: state_dir, now: now)
    expect(claim).not_to be_nil
    expect(presence.claim("claude", "chi-0001", state_dir: state_dir, now: now)).to be_nil
    expect(presence.marks("claude", project: "proj_1", state_dir: state_dir, now: now)).to eq([])

    presence.release(claim)
    expect(presence.marks("claude", project: "proj_1", state_dir: state_dir, now: now).map(&:session)).to eq(["chi-0001"])
    expect(presence.claim("claude", "chi-0001", state_dir: state_dir, now: now + 601)).to be_nil
  end

  it "says a mark is claimed while a pairing holds it, not once it is back, nor a claimed leftover past its 10 minutes" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    expect(presence.claimed?("claude", "chi-0001", state_dir: state_dir, now: now)).to be(false)

    claim = presence.claim("claude", "chi-0001", state_dir: state_dir, now: now)
    expect(presence.claimed?("claude", "chi-0001", state_dir: state_dir, now: now)).to be(true)
    expect(presence.claimed?("claude", "chi-0002", state_dir: state_dir, now: now)).to be(false)
    expect(presence.claimed?("claude", "chi-0001", state_dir: state_dir, now: now + 601)).to be(false)

    presence.release(claim)
    expect(presence.claimed?("claude", "chi-0001", state_dir: state_dir, now: now)).to be(false)
  end

  it "ends a session's wait, its claimed leftover too, and its pairings' files (unpair, delete)" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    presence.claim("claude", "chi-0001", state_dir: state_dir, now: now)
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    presence.paired!("claude", "c1aude00-0000-4000-8000-000000000001", "chi-0001", state_dir: state_dir)
    presence.paired!("claude", "c1aude00-0000-4000-8000-000000000001", "chi-0002", state_dir: state_dir)

    expect(presence.stop_waiting("claude", "chi-0001", state_dir: state_dir)).to be(true)
    expect(Dir.children(dir("waiting"))).to eq([])
    presence.unpaired!("claude", "chi-0001", state_dir: state_dir)
    expect(presence.paired_sessions("claude", "c1aude00-0000-4000-8000-000000000001", state_dir: state_dir)).to eq(["chi-0002"])
    expect(presence.stop_waiting("claude", "chi-0001", state_dir: state_dir)).to be(false)
  end

  it "leaves no empty peer session folder after its last pairing ends (unpair, a refresh's drop); a shared one stays" do
    one = "c1aude00-0000-4000-8000-000000000001"
    two = "c1aude00-0000-4000-8000-000000000002"
    presence.paired!("claude", one, "chi-0001", state_dir: state_dir)
    presence.paired!("claude", one, "chi-0002", state_dir: state_dir)
    presence.paired!("claude", two, "chi-0001", state_dir: state_dir)

    expect(presence.unpaired!("claude", "chi-0001", state_dir: state_dir)).to contain_exactly(dir("paired", one, "chi-0001"),
                                                                                              dir("paired", two, "chi-0001"))
    expect(Dir.children(dir("paired"))).to eq([one])
    presence.drop_paired("claude", one, "chi-0002", state_dir: state_dir)
    expect(Dir.children(dir("paired"))).to eq([])
  end

  it "removes a deleted session's marks and pairing files for every peer" do
    presence.wait!("codex", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)
    presence.paired!("claude", "c1aude00-0000-4000-8000-000000000001", "chi-0001", state_dir: state_dir)

    removed = presence.remove_session("chi-0001", state_dir: state_dir)

    expect(removed).not_to be_empty
    expect(presence.session_marks("chi-0001", state_dir: state_dir)).to eq([])
    expect(presence.paired_sessions("claude", "c1aude00-0000-4000-8000-000000000001", state_dir: state_dir)).to eq([])
  end

  it "carries a waiting mark to a continue's new link, keeping when it started" do
    presence.wait!("claude", session: "chi-0001", project: "proj_1", state_dir: state_dir, now: now)

    expect(presence.carry(from: "chi-0001", to: "chi-0002", state_dir: state_dir)).to eq(["claude"])
    expect(presence.waiting("claude", "chi-0001", state_dir: state_dir)).to be_nil
    expect(presence.waiting("claude", "chi-0002", state_dir: state_dir))
      .to have_attributes(session: "chi-0002", at: now.utc.iso8601)
  end

  it "never follows a link for the peer's folder, and lists nothing there" do
    FileUtils.mkdir_p(File.join(root, "elsewhere"))
    FileUtils.mkdir_p(File.dirname(dir))
    File.symlink(File.join(root, "elsewhere"), dir)

    expect(presence.here("claude", state_dir: state_dir)).to eq([])
    expect { presence.announce!(here(address: File.join(root, "x.sock")), state_dir: state_dir) }.to raise_error(Samagotchi::PeerMailbox::Invalid, /link/)
  end
end
