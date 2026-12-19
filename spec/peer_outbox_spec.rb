# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/peer_outbox"
require "samagotchi/peer_continue"

RSpec.describe Samagotchi::PeerOutbox do
  let(:root) { Dir.mktmpdir("peer-outbox") }
  let(:state_dir) { File.join(root, "sessions") }
  let(:id) { "session-12345678" }
  let(:address) { "vibe-session" }

  after { FileUtils.remove_entry(root) }

  def add(ref = "s-1", kind: "validate")
    described_class.add(id, "vibe", address: address, ref: ref, kind: kind, title: "title", text: "hello",
                                    state_dir: state_dir)
  end

  def flag(state, peer_session = address)
    File.join(File.dirname(state_dir), "peer_outbox", "vibe", state, peer_session)
  end

  def ended_flag(session_id = id)
    File.join(flag("ended"), session_id)
  end

  it "stores messages in the session and tracks offers and delivery with flags" do
    message = add
    expect(described_class.list(id, "vibe", state_dir: state_dir)).to eq([message])
    expect(message).to have_attributes(ref: "s-1", from: id[0, 8], state: "waiting")
    expect(File.exist?(flag("waiting"))).to be(true)
    described_class.offer(id, "vibe", [message], turn_id: "turn-1", via: "start", address: address, state_dir: state_dir)
    expect(File.exist?(flag("waiting"))).to be(false)
    expect(File.exist?(flag("offered"))).to be(true)
    described_class.confirm(id, "vibe", turn_id: "turn-1", address: address, state_dir: state_dir)
    expect(described_class.list(id, "vibe", state_dir: state_dir).first)
      .to have_attributes(state: "delivered", turn_id: "turn-1", via: "start")
    expect(File.exist?(flag("offered"))).to be(false)
  end

  it "prunes delivered rows to the newest twenty without removing waiting or offered rows" do
    25.times do |index|
      message = add("s-#{index + 1}")
      described_class.offer(id, "vibe", [message], turn_id: "turn-#{index}", via: "start",
                                                     address: address, state_dir: state_dir)
      described_class.confirm(id, "vibe", turn_id: "turn-#{index}", address: address, state_dir: state_dir)
    end
    waiting = add("s-26")
    offered = add("s-27")
    described_class.offer(id, "vibe", [offered], turn_id: "turn-26", via: "start",
                                                     address: address, state_dir: state_dir)

    rows = described_class.list(id, "vibe", state_dir: state_dir)
    expect(rows.select { |row| row.state == "delivered" }.map(&:ref)).to eq((6..25).map { |n| "s-#{n}" })
    expect(rows.last(2).map(&:state)).to eq(%w[waiting offered])
    expect(rows.find { |row| row.ref == waiting.ref }).not_to be_nil
  end

  it "limits waiting messages and ignores unreadable, malformed and linked files" do
    20.times { |n| add("s-#{n}") }
    expect { add("s-full") }.to raise_error(Samagotchi::PeerOutbox::Full, %r{wait for Vibe.*/vibe unpair}i)
    dir = described_class.peer_dir(id, "vibe", state_dir: state_dir)
    File.write(File.join(dir, "21.json"), "{")
    File.write(File.join(dir, "22.json"), "x" * (described_class::FILE_MAX_BYTES + 1))
    File.symlink(File.join(dir, "1.json"), File.join(dir, "23.json"))
    expect(described_class.list(id, "vibe", state_dir: state_dir).size).to eq(20)
  end

  it "reoffers unconfirmed messages, moves flags on re-pair and clears on unpair" do
    message = add
    described_class.offer(id, "vibe", [message], turn_id: "old", via: "end", address: address, state_dir: state_dir)
    described_class.requeue(id, "vibe", turn_id: "new", address: address, state_dir: state_dir)
    expect(described_class.list(id, "vibe", state_dir: state_dir).first).to have_attributes(state: "waiting", via: nil)
    described_class.sync_flags(id, "vibe", address: "new-session", state_dir: state_dir)
    expect(File.exist?(flag("waiting"))).to be(false)
    expect(File.exist?(flag("waiting", "new-session"))).to be(true)
    described_class.write_ended_flag(id, "vibe", address: "new-session", turn_id: "new", state_dir: state_dir)
    described_class.clear(id, "vibe", state_dir: state_dir)
    expect(described_class.list(id, "vibe", state_dir: state_dir)).to be_empty
    expect(File.exist?(flag("waiting", "new-session"))).to be(false)
    expect(File.exist?(ended_flag("new-session"))).to be(false)
  end

  it "leaves ended flags alone while syncing row states and confirming an offer" do
    message = add
    described_class.offer(id, "vibe", [message], turn_id: "turn-1", via: "end", address: address, state_dir: state_dir)
    described_class.write_ended_flag(id, "vibe", address: address, turn_id: "turn-1", state_dir: state_dir)

    described_class.confirm(id, "vibe", turn_id: "turn-1", address: address, state_dir: state_dir)
    described_class.sync_flags(id, "vibe", address: address, state_dir: state_dir)

    expect(File.read(ended_flag)).to eq("turn-1")
  end

  it "keeps the old flag if writing an offer fails" do
    message = add
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |write, path, *args, **kwargs|
      raise IOError, "interrupted" if path.end_with?("/1.json")

      write.call(path, *args, **kwargs)
    end
    expect do
      described_class.offer(id, "vibe", [message], turn_id: "turn-1", via: "start", address: address, state_dir: state_dir)
    end.to raise_error(IOError, "interrupted")
    expect(described_class.list(id, "vibe", state_dir: state_dir).first.state).to eq("waiting")
    expect(File.exist?(flag("waiting"))).to be(true)
  end

  it "copies waiting and offered messages on continue without changing the old records" do
    Samagotchi::PeerMailbox.pair(id, "vibe", address: address, from: "spec", state_dir: state_dir)
    first = add
    add("s-2", kind: "context")
    described_class.offer(id, "vibe", [first], turn_id: "turn-1", via: "end", address: address, state_dir: state_dir)
    described_class.write_ended_flag(id, "vibe", address: address, turn_id: "turn-1", state_dir: state_dir)
    Samagotchi::PeerContinue.carry(from: id, to: "new-link", state_dir: state_dir)
    expect(described_class.list(id, "vibe", state_dir: state_dir).map(&:state)).to eq(%w[offered waiting])
    expect(described_class.list("new-link", "vibe", state_dir: state_dir).map(&:state)).to eq(%w[waiting waiting])
    expect(described_class.list("new-link", "vibe", state_dir: state_dir).map(&:via)).to eq([nil, nil])
    expect(Dir.children(flag("waiting"))).to eq(["new-link"])
    expect(File.exist?(flag("offered"))).to be(false)
    expect(File.exist?(ended_flag)).to be(false)
    expect(File.exist?(ended_flag("new-link"))).to be(false)
  end

  it "does not create an outbox folder for a linked peer without an old outbox" do
    Samagotchi::PeerMailbox.pair(id, "claude", address: "/tmp/c.sock", from: "spec", state_dir: state_dir)

    Samagotchi::PeerContinue.carry(from: id, to: "new-link", state_dir: state_dir)

    peer_dir = File.join(File.dirname(state_dir), "peer_outbox", "claude")
    expect(File.exist?(peer_dir)).to be(false)
  end
end
