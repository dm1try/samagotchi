# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/left_inputs"
require "samagotchi/session"

# The files a dead worker left claimed (input/*.json.processing). Real workers
# killed at the exact points: worker_crash_e2e_spec.
RSpec.describe Samagotchi::LeftInputs do
  let(:tmpdir) { Dir.mktmpdir("left-inputs") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir).tap do |s|
      s.messages = [{ role: "user", content: "earlier" }, { role: "model", content: "ok" }]
      s.save(state_dir: tmpdir)
    end
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }
  let(:inbox) { Samagotchi::SessionInbox }
  let(:commands) { Samagotchi::SessionCommandCatalog.builtin_registry }
  let(:engine) { instance_double(Samagotchi::Engine, command_registry: commands) }

  before do
    allow(engine).to receive(:author_fields) { |author, **| Samagotchi::Steer.author_fields(author, "Ann") }
    allow(Samagotchi::Log).to receive(:info).and_call_original
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A message sent +age+ seconds ago that a worker claimed.
  def claimed(prompt, id: "m1", age: 60, **fields)
    file = inbox.claim_input_file(inbox.write_input(session_dir, prompt: prompt, client_id: "cli:send", enqueued_id: id, **fields))
    File.utime(Time.now - age, Time.now - age, file)
    file
  end

  def settle = described_class.settle(session, session_dir: session_dir, engine: engine)

  # What is in input/ now: waiting, claimed.
  def inputs = [inbox.find_new_input_files(session_dir), inbox.claimed_input_files(session_dir)].map(&:size)
  def texts = session.messages.map { |m| m[:content] }

  def expect_fate(fate, id: "m1")
    expect(Samagotchi::Log).to have_received(:info).with(:worker, "left_input", fate: fate, enqueued_id: id)
  end

  def died_in_turn(**fields)
    session.status = Samagotchi::Session::STATUS_RUNNING
    session.interrupted_turn = Samagotchi::InterruptedTurn.new(id: "t1", iteration: 1, enqueued_id: "q1", **fields)
  end

  it "puts a message no turn took back in the queue, as it was sent" do
    file = claimed("second", images: [{ file: "a.png", name: "a" }], author: "p:abc", delivery: "queue")

    expect(settle).not_to be_changed
    expect(inputs).to eq([1, 0])
    expect(inbox.read_input(file.delete_suffix(".processing")))
      .to have_attributes(prompt: "second", images: [{ file: "a.png", name: "a" }], delivery: "queue",
                          origin: have_attributes(client_id: "cli:send", enqueued_id: "m1", author: "p:abc"))
    expect(texts).to eq(%w[earlier ok])
    expect_fate(:queued)
  end

  it "queues a command too, and a message sent just under the age limit" do
    claimed("/thinking low")
    claimed("almost a day old", id: "m2", age: described_class::RUN_MAX_AGE - 60)
    settle
    expect(inputs).to eq([2, 0])
  end

  it "records a merged message into the dead turn, and deletes its file" do
    died_in_turn(merged: %w[m1])
    claimed("steer")

    expect(settle.mark).to have_attributes(id: "t1")
    expect(inputs).to eq([0, 0])
    expect(inbox.merged_into(session_dir, "m1")&.into).to eq("q1")
    expect(texts.last).to include("cancelled (worker-stopped)")
    expect_fate(:merged)
  end

  {
    "the dead turn ran it" => -> { died_in_turn(enqueued_id: "m1") },
    "the last turn ran it" => -> { session.last_turn = { "outcome" => "completed", "enqueued_id" => "m1", "ended_at" => (Time.now - 90).iso8601(3) } },
    "it has a reply" => -> { inbox.write_output(session_dir, "done", enqueued_id: "m1") },
    "its end is recorded" => -> { Samagotchi::TurnCheckpoint.record_command_outcome(session_dir, "m1", status: "ok") },
    "a turn merged it" => -> { inbox.mark_merged(session_dir, "m1", into: "q0") },
    "its sender took it back" => lambda {
      FileUtils.mkdir_p(File.join(session_dir, "input", "removed"))
      File.write(File.join(session_dir, "input", "removed", "m1"), "")
    }
  }.each do |why, trace|
    it "deletes the file of a message a turn took or nobody wants: #{why}" do
      instance_exec(&trace)
      claimed("second")
      settle
      expect(inputs).to eq([0, 0])
      expect(texts).not_to include("second")
      expect_fate(:taken)
    end
  end

  describe "a message that is too old to run, or has no id" do
    it "shows it as a cut turn, ends its wait, and deletes the file only once the session is saved" do
      claimed("ten days old", age: 10 * 86_400)

      left = settle
      expect(left).to be_changed
      expect(texts).to match(["earlier", "ok", "ten days old", /cancelled \(worker-stopped\)/])
      expect(session).to have_attributes(interrupted_turn: nil, turn_checkpoint: nil, status: "idle")
      expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, "m1")).to have_attributes(cancel_reason: "worker_stopped")
      expect(inputs).to eq([0, 1])
      left.saved!
      expect(inputs).to eq([0, 0])
      expect_fate(:shown)
    end

    it "shows it once when the owner is killed between the save and the delete" do
      claimed("no id", id: nil)
      2.times { settle }
      expect(texts.count("no id")).to eq(1)
      expect(inputs).to eq([0, 0])
    end

    it "shows it after the dead turn's end" do
      died_in_turn
      claimed("old", age: 2 * 86_400)
      settle
      expect(texts).to match(["earlier", "ok", /worker-stopped/, "old", /worker-stopped/])
    end

    it "keeps a participant's name and an agent's header" do
      claimed("from Ann", author: "p:abc", age: 2 * 86_400)
      agent = inbox.write_input(session_dir, prompt: "from codex", client_id: "agent:codex")
      inbox.claim_input_file(agent)
      settle

      ann, codex = session.messages.select { |m| m[:content].to_s.start_with?("from") }
      expect(ann).to include(author: "p:abc", author_name: "Ann")
      expect(codex).to include(client_id: "agent:codex", source: "agent:codex")
      expect(Samagotchi::Steer.wire_text(codex)).to match(/codex.*\nfrom codex\z/m)
    end
  end

  {
    "a file it can't read" => -> { File.write(claimed("x"), "{oops") },
    "an old command (its words may be private)" => -> { claimed("/model x", age: 2 * 86_400) },
    "a file claimed before a turn that ended since (an older chi's)" => lambda {
      claimed("later")
      session.last_turn = { "outcome" => "completed", "ended_at" => (Time.now + 60).iso8601(3) }
    }
  }.each do |what, arrange|
    it "leaves #{what} where it is, unseen" do
      instance_exec(&arrange)
      expect(settle).not_to be_changed
      expect(inputs).to eq([0, 1])
      expect(texts).to eq(%w[earlier ok])
    end
  end

  it "does nothing in a session with no inbox" do
    expect(settle).to have_attributes(mark: nil, shown: [], changed?: false)
  end
end
