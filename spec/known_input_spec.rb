# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/known_input"

RSpec.describe Samagotchi::KnownInput do
  let(:dir) { Dir.mktmpdir("known-input") }
  let(:id) { "123e4567-e89b-42d3-a456-426614174000" }
  let(:inbox) { Samagotchi::SessionInbox }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: dir) }

  after { FileUtils.remove_entry(dir) }

  def find(live: true, held: nil) = described_class.find(dir, id, session: session, live: live, held: held)
  def state(**) = find(**)&.state
  def write(prompt = "hi", **) = inbox.write_input(dir, prompt: prompt, enqueued_id: id, **)
  def taken(**) = described_class.mark_taken(dir, id, kind: "turn", digest: described_class.digest("hi"), **)
  def settle_command(status) = Samagotchi::TurnCheckpoint.record_command_outcome(dir, id, status: status)

  def ended(outcome) = session.last_turn = Samagotchi::LastTurn.new(outcome: outcome, enqueued_id: id)

  it "knows nothing of an id it never had, nor of one that can't name a file" do
    expect(find).to be_nil
    expect(described_class.find(dir, "../x", session: session, live: true)).to be_nil
  end

  it "says where a message is: waiting, claimed, running, over" do
    file = write
    expect([state, state(live: false)]).to eq(%i[queued queued])
    claimed = inbox.claim_input_file(file)
    # One that a dead worker claimed and never began waits for the next start.
    expect([state, state(live: false)]).to eq(%i[running queued])
    taken
    session.interrupted_turn = { "iteration" => 1, "enqueued_id" => id }
    expect([state, state(live: false)]).to eq(%i[running done])
    FileUtils.rm_f(claimed)
    session.interrupted_turn = nil
    expect(state).to eq(:done)
  end

  it "still knows a turn that another one followed, and tells a rolled back one" do
    taken
    session.last_turn = Samagotchi::LastTurn.new(outcome: "completed", enqueued_id: "other")
    expect(state).to eq(:done)
    expect(inbox.input_taken?(dir, session, id)).to be(true)
    described_class.mark_restored(dir, id)
    expect(find).to have_attributes(state: :failed, digest: described_class.digest("hi"))
  end

  it "reads what an older chi left: the last turn, a reply, a merge, a dead worker's turn, a refusal, a removal" do
    ended("completed")
    expect(state).to eq(:done)
    ended("failed")
    expect(state).to eq(:failed)
    session.last_turn = nil
    Samagotchi::TurnCheckpoint.record_refused(dir, id, reason: "cap_reached")
    expect(state).to eq(:failed)
    FileUtils.rm_rf(File.join(dir, "input"))
    inbox.mark_merged(dir, id, into: "t1")
    expect(state).to eq(:done)
    FileUtils.rm_rf(File.join(dir, "input"))
    inbox.write_output(dir, "reply", enqueued_id: id)
    expect(state).to eq(:done)
    FileUtils.rm_rf(File.join(dir, "output"))
    write(delivery: "queue")
    inbox.take_queued_input(dir, id)
    expect(state).to eq(:removed)
  end

  it "says how a command ended, unknown when nothing says, and lets one that never ran come again" do
    described_class.mark_taken(dir, id, kind: "command", digest: nil)
    expect(state).to eq(:unknown)
    settle_command("error")
    expect(find).to have_attributes(state: :done, outcome: "failed")
    FileUtils.rm_rf(File.join(dir, "input"))
    %w[busy dropped].each do |status|
      settle_command(status)
      expect(find).to be_nil
      expect(inbox.input_taken?(dir, session, id)).to be(false)
    end
  end

  it "takes a worker's memory for what no file says" do
    expect(%i[queued held running ended].map { |held| state(held: held) }).to eq(%i[queued queued running unknown])
  end

  it "tells another text, image or anchor from the same line; without a digest it can't, and reads it as the same" do
    turn = "123e4567-e89b-42d3-a456-426614174001"
    same = described_class.digest(" hi\n", images: [{ file: "a.png", name: "x" }], anchors: { revises: { turn_id: turn } })
    write("hi", images: [{ file: "a.png", name: "y" }], anchors: { "revises" => { "turn_id" => turn } })
    expect(find.other?(same)).to be(false)
    [described_class.digest("ho"), described_class.digest("hi"),
     described_class.digest("hi", images: [{ file: "a.png" }])].each { |other| expect(find.other?(other)).to be(true) }
    expect(described_class::Known.new(state: :done).other?(same)).to be(false)
  end

  # The drain's record is of the text alone (Worker::TurnDrainPart): whatever
  # else the digest counts must keep an input out of a running turn.
  it "counts nothing but the text of an input a running turn may merge" do
    turn = "123e4567-e89b-42d3-a456-426614174001"
    plain = described_class.digest("hi")
    extras = { images: [{ file: "a.png" }] }, { anchors: { "verify" => { "turn_id" => turn, "quote" => "q" } } },
             { anchors: { "revises" => { "turn_id" => turn } } },
             { anchors: { "reply_for" => { "formatting" => "plain", "room" => "short", "choices" => 3, "detail" => false } } }
    read = [{}, *extras].map do |extra|
      data = JSON.parse(File.read(write("hi", **extra)))
      [described_class.digest_of_file(data) == plain, inbox.turn_end_data?(data)]
    end
    expect(read).to eq([[true, false]] + ([[false, true]] * Samagotchi::TurnAnchors.members.size.succ))
  end

  it "reads a record that can't be parsed as taken, and prunes the old ones" do
    taken
    path = File.join(dir, "input", "taken", id)
    File.write(path, "{oops")
    expect(state).to eq(:done)
    File.utime(Time.now, Time.now - Samagotchi::SessionInbox::TOMBSTONE_MAX_AGE - 1, path)
    expect(described_class.prune(dir)).to eq(1)
    expect(find).to be_nil
  end
end
