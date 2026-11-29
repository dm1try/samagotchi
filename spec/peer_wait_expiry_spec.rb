# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/peer_wait_expiry"
require "samagotchi/peer_presence"
require "samagotchi/peer_registry"

# The worker's check for a /claude pair wait that ran out (owner decision 7): between turns, at its start and on each
# pass, a mark of this session past its 10 minutes is removed and the peer's bundle says so once (the
# :peer_wait_ended event, ctx.notify there). Only this session's worker removes a timed-out mark.
RSpec.describe Samagotchi::PeerWaitExpiry do
  let(:root) { Dir.mktmpdir("pwe") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:presence) { Samagotchi::PeerPresence }
  let(:registry) { Samagotchi::PeerRegistry.new.tap { |r| r.declare("claude", bundle: "claude-peer") } }
  let(:ended) { [] }
  let(:now) { Time.utc(2026, 11, 29, 12) }
  let(:expiry) { described_class.new(session_id: "chi-0001", state_dir: state_dir, registry: registry, on_ended: ->(peer) { ended << peer }) }

  after { FileUtils.remove_entry(root) }

  def wait!(peer = "claude", at: now - 601) = presence.wait!(peer, session: "chi-0001", project: "p", state_dir: state_dir, now: at)

  it "removes a mark past its 10 minutes and says so once" do
    wait!

    expiry.call(now: now)
    expiry.call(now: now)

    expect(ended).to eq(["claude"])
    expect(presence.waiting("claude", "chi-0001", state_dir: state_dir)).to be_nil
  end

  it "leaves a fresh mark, and another session's stale one" do
    wait!(at: now - 60)
    presence.wait!("claude", session: "chi-0002", project: "p", state_dir: state_dir, now: now - 900)

    expiry.call(now: now)

    expect(ended).to eq([])
    expect(presence.waiting("claude", "chi-0001", state_dir: state_dir)).not_to be_nil
    expect(presence.waiting("claude", "chi-0002", state_dir: state_dir)).not_to be_nil
  end

  it "removes without a word a mark of a session paired meanwhile, or of a peer no bundle declares" do
    wait!
    wait!("codex")
    Samagotchi::PeerMailbox.pair("chi-0001", "claude", address: "/tmp/x.sock", from: "x", state_dir: state_dir)

    expiry.call(now: now)

    expect(ended).to eq([])
    expect(presence.session_marks("chi-0001", state_dir: state_dir)).to eq([])
  end

  it "checks the folder at most every few seconds (it runs on every pass)" do
    expect(Samagotchi::PeerPresence).to receive(:session_marks).once.and_call_original
    expiry.call(now: now)
    expiry.call(now: now + 1)
  end
end
