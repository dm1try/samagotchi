# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/session_inbox"
require "samagotchi/turn_checkpoint"

RSpec.describe Samagotchi::SessionInbox do
  let(:tmpdir) { Dir.mktmpdir("session-inbox-spec") }

  after { FileUtils.rm_rf(tmpdir) }

  describe ".checked_text" do
    it "names what it checks in its errors, a note by default" do
      expect { described_class.checked_text(" \n") }.to raise_error(described_class::NoteRejected, "the note is empty")
      expect { described_class.checked_text("", noun: "message") }.to raise_error(described_class::NoteRejected, "the message is empty")
      big = "x" * (described_class::NOTE_MAX_BYTES + 1)
      expect { described_class.checked_text(big, noun: "message") }
        .to raise_error(described_class::NoteRejected, "the message is 16385 bytes; the limit is 16 KiB (16384 bytes)")
    end

    it "answers the text stripped" do
      expect(described_class.checked_text("  hi\n", noun: "message")).to eq("hi")
    end
  end

  describe ".enqueued_id_for" do
    it "is stable for one key, different for two, and shaped as a UUID v5 a Bridge keeps" do
      one = described_class.enqueued_id_for("ask:r1")
      expect(described_class.enqueued_id_for("ask:r1")).to eq(one)
      expect(described_class.enqueued_id_for("ask:r2")).not_to eq(one)
      expect(one).to match(described_class::ENQUEUED_ID_UUID)
      expect(described_class.valid_enqueued_id?(one)).to be(true)
      expect(one[14]).to eq("5")
      expect(one[19]).to match(/\A[89ab]\z/)
    end
  end

  describe "input files" do
    let(:session_dir) { Samagotchi::Session.session_dir("abc", state_dir: tmpdir) }
    let(:input_dir) { File.join(session_dir, described_class::INPUT_DIR) }

    it "names an input, a note and a reply file by the now: given, the real clock by default" do
      at = Time.utc(2026, 10, 23, 12, 0, 0) + Rational(123_456_789, 1_000_000_000)
      expect(File.basename(described_class.write_input(session_dir, prompt: "hi", now: at))).to eq("20261023120000123456789.json")
      note = described_class.write_note("abc", text: "fyi", state_dir: tmpdir, now: at)
      expect(File.basename(note)).to match(/\A20261023120000123456789-\h{6}\.json\z/)
      expect(JSON.parse(File.read(note))["created_at"]).to eq(at.iso8601)
      described_class.write_output(session_dir, "done", now: at)
      expect(Dir.children(File.join(session_dir, described_class::OUTPUT_DIR))).to eq(["20261023120000123456789.txt"])
      before = Time.now.strftime("%Y%m%d%H%M%S%9N")
      expect(File.basename(described_class.write_input(session_dir, prompt: "now"), ".json")).to be >= before
    end

    it "lists the messages that wait, oldest first, and leaves their files as they are" do
      at = Time.utc(2026, 12, 23, 9, 0, 0)
      image = { file: "a.png", name: "shot.png" }
      described_class.write_input(session_dir, prompt: "second", enqueued_id: "id-2", delivery: "queue", now: at + 1)
      described_class.write_input(session_dir, prompt: "first", client_id: "web:1", enqueued_id: "id-1", images: [image],
                                               author: "participant:p1", now: at)
      before = Dir.children(input_dir).to_h { |name| [name, File.read(File.join(input_dir, name))] }

      expect(described_class.waiting_inputs(session_dir)).to eq(
        [{ enqueued_id: "id-1", client_id: "web:1", prompt: "first", images: [image], author: "participant:p1" },
         { enqueued_id: "id-2", prompt: "second", delivery: "queue" }]
      )
      expect(Dir.children(input_dir).to_h { |name| [name, File.read(File.join(input_dir, name))] }).to eq(before)
    end

    it "leaves out a claimed, a broken, an empty and an id-less file, and one that goes as it is read" do
      described_class.write_input(session_dir, prompt: "kept", enqueued_id: "id-1")
      described_class.claim_input_file(described_class.write_input(session_dir, prompt: "claimed", enqueued_id: "id-2"))
      described_class.write_input(session_dir, prompt: " ", enqueued_id: "id-3")
      described_class.write_input(session_dir, prompt: "no id")
      File.write(File.join(input_dir, "1.json"), "{nope")
      File.symlink(File.join(input_dir, "gone"), File.join(input_dir, "2.json"))

      expect(described_class.waiting_inputs(session_dir).map { |entry| entry[:prompt] }).to eq(["kept"])
      expect(described_class.waiting_inputs(File.join(tmpdir, "none"))).to eq([])
    end

    it "does not read a plain-text input file" do
      FileUtils.mkdir_p(input_dir)
      File.write(File.join(input_dir, "1.txt"), "hi")

      expect(described_class.find_new_input_files(session_dir)).to eq([])
    end

    it "writes delivery only for queue: a step-boundary or cut message adds no key" do
      plain = described_class.write_input(session_dir, prompt: "hi")
      cut = described_class.write_input(session_dir, prompt: "hi", delivery: "cut")

      expect(JSON.parse(File.read(plain))).not_to have_key("delivery")
      expect(JSON.parse(File.read(cut))).not_to have_key("delivery")
    end

    it "round-trips a queued message" do
      path = described_class.write_input(session_dir, prompt: "later", client_id: "cli:send", delivery: "queue")

      expect(JSON.parse(File.read(path))["delivery"]).to eq("queue")
      expect(described_class.read_input(path))
        .to eq(described_class::Input.new(prompt: "later", origin: { client_id: "cli:send" }, delivery: "queue"))
    end

    it "round-trips a verified claim anchor with the queued prompt" do
      verify = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim" }
      path = described_class.write_input(session_dir, prompt: "check this", anchors: { verify: verify })

      expect(JSON.parse(File.read(path))["verify"]).to eq("turn_id" => verify[:turn_id], "quote" => verify[:quote])
      expect(described_class.read_input(path).anchors.verify).to eq(Samagotchi::VerifyAnchor.new(**verify))
    end

    it "round-trips a Revise turn's draft with the queued prompt" do
      revises = { turn_id: "123e4567-e89b-12d3-a456-426614174000" }
      path = described_class.write_input(session_dir, prompt: "shorter", anchors: { revises: revises })

      expect(JSON.parse(File.read(path))).to include("revises" => { "turn_id" => revises[:turn_id] })
      expect(JSON.parse(File.read(path))).not_to have_key("verify")
      expect(described_class.read_input(path).anchors).to eq(Samagotchi::TurnAnchors.new(revises: revises))
    end

    it "reads a file that names no anchor with none" do
      path = described_class.write_input(session_dir, prompt: "plain", anchors: { revises: { turn_id: "bad" } })

      expect(JSON.parse(File.read(path))).not_to have_key("revises")
      expect(described_class.read_input(path).anchors).to be_nil
    end

    it "reads an old file that carries no delivery as a step-boundary message" do
      FileUtils.mkdir_p(input_dir)
      old = File.join(input_dir, "20260101000000000000000.json")
      File.write(old, JSON.generate({ "prompt" => "hi", "client_id" => "web:1" }))

      expect(described_class.read_input(old)).to eq(described_class::Input.new(prompt: "hi", origin: { client_id: "web:1" }))
    end

    it "reads a file that holds JSON but no object (an array, a number, null) as an unreadable one" do
      FileUtils.mkdir_p(input_dir)
      ["[1,2]", "5", "null", '"hi"'].each_with_index do |json, i|
        path = File.join(input_dir, "2026010100000000000000#{i}.json")
        File.write(path, json)

        expect(described_class.read_input(path)).to eq(described_class::UNREADABLE_INPUT)
      end
    end

    describe ".waits_for_turn_end?" do
      it "answers true for an image message and a queued one, false for a plain or cut line" do
        with_images = described_class.write_input(session_dir, prompt: "look", images: [{ file: "a.png", name: "a" }])
        queued = described_class.write_input(session_dir, prompt: "later", delivery: Samagotchi::Delivery::QUEUE)
        text = described_class.write_input(session_dir, prompt: "hi")
        cut = described_class.write_input(session_dir, prompt: "now", delivery: Samagotchi::Delivery::CUT)

        expect(described_class.waits_for_turn_end?(with_images)).to be(true)
        expect(described_class.waits_for_turn_end?(queued)).to be(true)
        expect(described_class.waits_for_turn_end?(text)).to be(false)
        expect(described_class.waits_for_turn_end?(cut)).to be(false)
      end

      it "lets a participant's next-step line go into their own running turn only, and nobody else's into it" do
        theirs = described_class.write_input(session_dir, prompt: "hi", author: "p:p_1")
        queued = described_class.write_input(session_dir, prompt: "later", author: "p:p_1", delivery: Samagotchi::Delivery::QUEUE)
        other = described_class.write_input(session_dir, prompt: "Sam's", author: "p:p_2")
        owner = described_class.write_input(session_dir, prompt: "mine")
        waits = ->(running) { [theirs, queued, other, owner].map { |file| described_class.waits_for_turn_end?(file, running_author: running) } }

        expect(waits.call("p:p_1")).to eq([false, true, true, true])
        expect(waits.call("p:p_2")).to eq([true, true, false, true])
        expect(waits.call(nil)).to eq([true, true, true, false])
      end

      it "answers true for a participant's line whatever its delivery, in the owner's turn: theirs is a turn of its own" do
        cut = described_class.write_input(session_dir, prompt: "now", delivery: Samagotchi::Delivery::CUT, author: "p:p_1",
                                                       enqueued_id: "e9")
        plain = described_class.write_input(session_dir, prompt: "hi", author: "p:p_1")
        owner = described_class.write_input(session_dir, prompt: "mine", author: "owner")

        expect([cut, plain, owner].map { |file| described_class.waits_for_turn_end?(file) }).to eq([true, true, false])
        expect(described_class.waiting_input(session_dir, "e9")).to eq(:turn_end)
      end

      it "answers true for a Verify line: merged as a steer, it would lose its claim anchor" do
        verify = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim" }
        file = described_class.write_input(session_dir, prompt: "check", anchors: { verify: verify }, enqueued_id: "e7")

        expect(described_class.waits_for_turn_end?(file)).to be(true)
        expect(described_class.waiting_input(session_dir, "e7")).to eq(:turn_end)
      end

      it "answers true for a Revise line: merged as a steer, it would lose the draft it revises" do
        revises = { turn_id: "123e4567-e89b-12d3-a456-426614174000" }
        file = described_class.write_input(session_dir, prompt: "shorter", anchors: { revises: revises }, enqueued_id: "e8")

        expect(described_class.waits_for_turn_end?(file)).to be(true)
        expect(described_class.waiting_input(session_dir, "e8")).to eq(:turn_end)
      end

      it "answers false for a file it cannot read" do
        FileUtils.mkdir_p(input_dir)
        broken = File.join(input_dir, "20260101000000000000001.json")
        File.write(broken, "not json")

        expect(described_class.waits_for_turn_end?(broken)).to be(false)
      end
    end

    describe ".steer_waiting?" do
      def waiting_after(**fields)
        described_class.write_input(session_dir, **fields)
        described_class.steer_waiting?(session_dir)
      end

      it "answers true for a person's next-step line: the web's, a TUI's, chi send's and a delegating parent's" do
        %w[web:1 tui:42 cli:send delegate:abc].each do |client_id|
          FileUtils.rm_rf(input_dir)
          expect(waiting_after(prompt: "hi", client_id: client_id)).to be(true), client_id
        end
        FileUtils.rm_rf(input_dir)
        expect(waiting_after(prompt: "now", delivery: Samagotchi::Delivery::CUT)).to be(true)
      end

      it "answers false for a line held for the turn's end, an empty one, or a plugin's" do
        expect(waiting_after(prompt: "later", delivery: Samagotchi::Delivery::QUEUE)).to be(false)
        expect(waiting_after(prompt: "look", images: [{ file: "a.png", name: "a" }])).to be(false)
        expect(waiting_after(prompt: "hi", author: "p:p_1")).to be(false)
        expect(waiting_after(prompt: "nudge", client_id: Samagotchi::ClientId::PLUGIN)).to be(false)
        expect(waiting_after(prompt: " \n", client_id: "web:1")).to be(false)
      end

      it "with person: counts only a person's line, also behind an agent's" do
        %w[agent:claude delegate:abc plugin schedule:s1].each do |client_id|
          described_class.write_input(session_dir, prompt: "hi", client_id: client_id)
        end
        expect(described_class.steer_waiting?(session_dir)).to be(true)
        expect(described_class.steer_waiting?(session_dir, person: true)).to be(false)
        described_class.write_input(session_dir, prompt: "hi", client_id: "web:1")
        expect(described_class.steer_waiting?(session_dir, person: true)).to be(true)
      end

      it "answers false for an empty inbox, an unreadable file and one claimed meanwhile" do
        expect(described_class.steer_waiting?(session_dir)).to be(false)
        FileUtils.mkdir_p(input_dir)
        File.write(File.join(input_dir, "20260101000000000000001.json"), "not json")
        expect(described_class.steer_waiting?(session_dir)).to be(false)

        vanished = described_class.write_input(session_dir, prompt: "hi")
        allow(File).to receive(:read).and_call_original
        allow(File).to receive(:read).with(vanished).and_raise(Errno::ENOENT)
        expect(described_class.steer_waiting?(session_dir)).to be(false)
      end

      it "only peeks: the file stays for the drain" do
        file = described_class.write_input(session_dir, prompt: "hi")

        2.times { expect(described_class.steer_waiting?(session_dir)).to be(true) }
        expect(described_class.find_new_input_files(session_dir)).to eq([file])
      end
    end

    describe "pruning the per-input tombstones (.prune_removed, TurnCheckpoint.prune_settled)" do
      def tombstone(subdir, id, age:)
        dir = File.join(input_dir, subdir)
        FileUtils.mkdir_p(dir)
        path = File.join(dir, id)
        File.write(path, "")
        File.utime(Time.now - age, Time.now - age, path)
        path
      end

      it "drops only the ones older than TOMBSTONE_MAX_AGE, removed and settled alike" do
        max = described_class::TOMBSTONE_MAX_AGE
        old_removed = tombstone(described_class::REMOVED_DIR, "r-old", age: max + 60)
        new_removed = tombstone(described_class::REMOVED_DIR, "r-new", age: max - 60)
        old_settled = tombstone(Samagotchi::TurnCheckpoint::SETTLED_DIR, "s-old", age: max + 60)
        new_settled = tombstone(Samagotchi::TurnCheckpoint::SETTLED_DIR, "s-new", age: 0)

        expect(described_class.prune_removed(session_dir)).to eq(1)
        expect(Samagotchi::TurnCheckpoint.prune_settled(session_dir)).to eq(1)
        expect([old_removed, old_settled].map { |f| File.exist?(f) }).to eq([false, false])
        expect([new_removed, new_settled].map { |f| File.exist?(f) }).to eq([true, true])
        expect(described_class.removed?(session_dir, "r-new")).to be(true)
      end

      it "drops the merge records past the same age (.prune_merged)" do
        max = described_class::TOMBSTONE_MAX_AGE
        old_merged = tombstone(described_class::MERGED_DIR, "m-old", age: max + 60)
        new_merged = tombstone(described_class::MERGED_DIR, "m-new", age: 0)

        expect(described_class.prune_merged(session_dir)).to eq(1)
        expect([old_merged, new_merged].map { |f| File.exist?(f) }).to eq([false, true])
      end

      it "is a no-op for a session without any" do
        expect(described_class.prune_merged(session_dir)).to eq(0)
        expect(described_class.prune_removed(session_dir)).to eq(0)
        expect(Samagotchi::TurnCheckpoint.prune_settled(session_dir)).to eq(0)
      end
    end

    describe "merge records (.mark_merged, .merged_into)" do
      it "records which turn's enqueued_id a merged input went into, and reads it back" do
        at = Time.utc(2026, 11, 8, 12, 0, 0)
        described_class.mark_merged(session_dir, "m1", into: "host-1", now: at)

        raw = JSON.parse(File.read(File.join(input_dir, described_class::MERGED_DIR, "m1")))
        expect(raw).to eq("into" => "host-1", "at" => at.iso8601(3))
        expect(described_class.merged_into(session_dir, "m1")).to eq(described_class::Merge.new(into: "host-1", at: at))
        expect(described_class.merged_into(session_dir, "m2")).to be_nil
      end

      it "writes nothing for an id that can't name a file, nor for a turn with no id" do
        described_class.mark_merged(session_dir, "../x", into: "host-1")
        described_class.mark_merged(session_dir, "m1", into: nil)
        described_class.mark_merged(session_dir, nil, into: "host-1")

        expect(Dir.exist?(File.join(input_dir, described_class::MERGED_DIR))).to be(false)
        expect(described_class.merged_into(session_dir, "../x")).to be_nil
      end

      it "reads nil for an unreadable record, and a failed write only logs" do
        dir = File.join(input_dir, described_class::MERGED_DIR)
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "m1"), "{nope")
        expect(described_class.merged_into(session_dir, "m1")).to be_nil
        File.write(File.join(dir, "m2"), JSON.generate("into" => "../x"))
        expect(described_class.merged_into(session_dir, "m2")).to be_nil

        allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::EACCES)
        allow(Samagotchi::Log).to receive(:warn)
        described_class.mark_merged(session_dir, "m3", into: "host-1")
        expect(Samagotchi::Log).to have_received(:warn).with(:worker, "merge_record_write_failed", hash_including(enqueued_id: "m3"))
      end

      it "is outside every input/*.json glob" do
        described_class.mark_merged(session_dir, "m1", into: "host-1")
        expect(described_class.find_new_input_files(session_dir)).to eq([])
        expect(described_class.claimed_input_files(session_dir)).to eq([])
      end
    end

    describe ".take_queued_input" do
      def write(prompt, id, **options)
        described_class.write_input(session_dir, prompt: prompt, client_id: "tui:1", enqueued_id: id, **options)
      end

      it "takes back a queued input: the file goes, its tombstone stays, and it answers what it held" do
        write("first", "id-1", delivery: "queue")
        write("second", "id-2", delivery: "queue")

        status, input = described_class.take_queued_input(session_dir, "id-2")

        expect(status).to eq(:removed)
        expect(input.prompt).to eq("second")
        expect(described_class.find_new_input_files(session_dir).map { |f| JSON.parse(File.read(f))["prompt"] }).to eq(["first"])
        expect(Dir.glob(File.join(input_dir, "*.processing"))).to eq([])
        expect(described_class.removed?(session_dir, "id-2")).to be(true)
        expect(described_class.removed?(session_dir, "id-1")).to be(false)
      end

      it "takes an image message too (it waits for the turn's end as well)" do
        write("look", "id-img", images: [{ file: "a.png", name: "a" }])

        expect(described_class.take_queued_input(session_dir, "id-img").first).to eq(:removed)
      end

      it "warns when writing a removal tombstone fails but still removes the queued input" do
        write("later", "id-1", delivery: "queue")
        error = Errno::EACCES.new("tombstone")
        allow(Samagotchi::AtomicFile).to receive(:write).and_raise(error)
        allow(Samagotchi::Log).to receive(:warn)

        status, input = described_class.take_queued_input(session_dir, "id-1")

        expect([status, input.prompt]).to eq([:removed, "later"])
        expect(described_class.find_new_input_files(session_dir)).to be_empty
        expect(Samagotchi::Log).to have_received(:warn).with(:bridge, "removed_tombstone_write_failed",
                                                             error: "Errno::EACCES", msg: error.message)
      end

      it "leaves a next-step file where it is: a running turn's drain may merge it any moment" do
        path = write("now", "id-plain")

        expect(described_class.take_queued_input(session_dir, "id-plain")).to eq([:not_queued, nil])
        expect(File.exist?(path)).to be(true)
        expect(described_class.removed?(session_dir, "id-plain")).to be(false)
      end

      it "answers :claimed when a turn took the file (renamed to .processing), :none for an unknown id" do
        path = write("later", "id-1", delivery: "queue")
        described_class.claim_input_file(path)

        expect(described_class.take_queued_input(session_dir, "id-1")).to eq([:claimed, nil])
        expect(described_class.take_queued_input(session_dir, "nope")).to eq([:none, nil])
        expect(described_class.take_queued_input(session_dir, "")).to eq([:none, nil])
        expect(described_class.removed?(session_dir, "id-1")).to be(false)
      end

      it "answers :claimed when the drain wins the rename after the file was read" do
        path = write("later", "id-1", delivery: "queue")
        allow(described_class).to receive(:claim_input_file).with(path).and_return(nil)

        expect(described_class.take_queued_input(session_dir, "id-1")).to eq([:claimed, nil])
        expect(described_class.removed?(session_dir, "id-1")).to be(false)
      end

      it "deletes the claimed file even when it can't be read, and still answers removed" do
        write("later", "id-1", delivery: "queue")
        allow(described_class).to receive(:read_input).and_raise(Errno::EIO)

        expect(described_class.take_queued_input(session_dir, "id-1")).to eq([:removed, described_class::UNREADABLE_INPUT])
        expect(Dir.glob(File.join(input_dir, "*.processing"))).to eq([])
        expect(described_class.removed?(session_dir, "id-1")).to be(true)
      end

      it "writes the tombstone before it claims the file, so no look sees it claimed and not removed" do
        path = write("later", "id-1", delivery: "queue")
        tombstoned_at_claim = nil
        allow(described_class).to receive(:claim_input_file).with(path).and_wrap_original do |original, file|
          tombstoned_at_claim = described_class.removed?(session_dir, "id-1")
          original.call(file)
        end

        expect(described_class.take_queued_input(session_dir, "id-1").first).to eq(:removed)
        expect(tombstoned_at_claim).to be(true)
      end

      it "writes no tombstone for an id unsafe in a file name" do
        write("later", "../x", delivery: "queue")

        expect(described_class.take_queued_input(session_dir, "../x").first).to eq(:removed)
        expect(described_class.removed?(session_dir, "../x")).to be(false)
        expect(Dir.exist?(File.join(input_dir, described_class::REMOVED_DIR))).to be(false)
      end
    end
  end

  describe "reply files" do
    let(:session_dir) { File.join(tmpdir, "s") }
    let(:output_dir) { File.join(session_dir, described_class::OUTPUT_DIR) }

    it "names a turn's reply by time, with its input's enqueued_id when it has one; the names still sort by time" do
      # No pause between: each name's timestamp has nanosecond digits, which two writes never share.
      described_class.write_output(session_dir, "bare")
      described_class.write_output(session_dir, "mine", enqueued_id: "1b2c-3d")
      described_class.write_output(session_dir, "odd id", enqueued_id: "../x")

      names = Dir.children(output_dir).sort
      expect(names.map { |n| File.read(File.join(output_dir, n)) }).to eq(["bare", "mine", "odd id"])
      expect(names[0]).to match(/\A\d{23}\.txt\z/)
      expect(names[1]).to match(/\A\d{23}-1b2c-3d\.txt\z/)
      expect(names[2]).to match(/\A\d{23}\.txt\z/)
      # Same timestamp: "-" sorts before ".", the id'd name first.
      expect(["20261013000000000000001.txt", "20261013000000000000001-a.txt"].max).to eq("20261013000000000000001.txt")
      expect(described_class.read_outputs(session_dir)).to eq(["bare", "mine", "odd id"])
    end

    it "finds the reply of one input's turn" do
      expect(described_class.reply_for(session_dir, "q1")).to be_nil
      described_class.write_output(session_dir, "other", enqueued_id: "q2")
      expect(described_class.reply_for(session_dir, "q1")).to be_nil
      described_class.write_output(session_dir, "mine", enqueued_id: "q1")
      expect(File.read(File.join(output_dir, described_class.reply_for(session_dir, "q1")))).to eq("mine")
      expect(described_class.reply_for(session_dir, nil)).to be_nil
    end

    it "says how an input with an enqueued_id still waits unclaimed: for the turn's end, to merge, or not at all" do
      expect(described_class.waiting_input(session_dir, "q1")).to be_nil
      path = described_class.write_input(session_dir, prompt: "later", enqueued_id: "q1", delivery: "queue")
      described_class.write_input(session_dir, prompt: "other", enqueued_id: "q2")
      expect(described_class.waiting_input(session_dir, "q1")).to eq(:turn_end)
      expect(described_class.waiting_input(session_dir, nil)).to be_nil

      described_class.claim_input_file(path)
      expect(described_class.waiting_input(session_dir, "q1")).to be_nil
      expect(described_class.waiting_input(session_dir, "q2")).to eq(:merges)
    end
  end

  describe "context notes" do
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").tap do |s|
        s.save(state_dir: tmpdir)
      end
    end
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }
    let(:notes_dir) { File.join(session_dir, described_class::NOTES_DIR) }

    it "writes a note to notes/, never to input/" do
      path = described_class.write_note(session.id, text: "  deploy frozen  \n", source: "slack", state_dir: tmpdir)

      expect(File.dirname(path)).to eq(notes_dir)
      expect(path).to end_with(".json")
      expect(described_class.find_new_input_files(session_dir)).to be_empty
      record = JSON.parse(File.read(path))
      expect(record).to include("text" => "deploy frozen", "source" => "slack")
      expect(record["created_at"]).to match(/\A\d{4}-\d\d-\d\dT/)
      expect(record).not_to have_key("from_session")
    end

    it "keeps the sending session and its folder" do
      path = described_class.write_note(session.id, text: "api moved", source: "session",
                                                    from_session: "3f2a1c00-1111", from_cwd: "/work/foo", state_dir: tmpdir)

      expect(JSON.parse(File.read(path))).to include("from_session" => "3f2a1c00-1111", "from_cwd" => "/work/foo")
    end

    it "doesn't bring back a session that is gone (deleted: no file, no folder)" do
      gone = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").id

      expect { described_class.write_note(gone, text: "late", state_dir: tmpdir) }.to raise_error(Samagotchi::Session::NotFound)
      expect(Dir.exist?(Samagotchi::Session.session_dir(gone, state_dir: tmpdir))).to be(false)
    end

    it "defaults the source to cli" do
      path = described_class.write_note(session.id, text: "x", state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["source"]).to eq("cli")
    end

    it "rejects an empty note" do
      expect { described_class.write_note(session.id, text: " \n\t", state_dir: tmpdir) }
        .to raise_error(described_class::NoteRejected, /empty/)
      expect(Dir.exist?(notes_dir) && Dir.children(notes_dir)).to be_falsey.or eq([])
    end

    it "rejects a note over 16 KiB instead of cutting it" do
      big = "a" * ((16 * 1024) + 1)
      expect { described_class.write_note(session.id, text: big, state_dir: tmpdir) }
        .to raise_error(described_class::NoteRejected, /16 KiB/)
      expect(described_class.write_note(session.id, text: "a" * (16 * 1024), state_dir: tmpdir)).to be_a(String)
    end

    it "counts bytes, not characters" do
      expect { described_class.write_note(session.id, text: "ж" * ((8 * 1024) + 1), state_dir: tmpdir) }
        .to raise_error(described_class::NoteRejected)
    end

    it "lists notes oldest first, and a claim moves one out of the way" do
      first = described_class.write_note(session.id, text: "one", state_dir: tmpdir)
      second = described_class.write_note(session.id, text: "two", state_dir: tmpdir)

      expect(described_class.find_new_note_files(session_dir)).to eq([first, second])

      claimed = described_class.claim_note_file(first)
      expect(claimed).to eq("#{first}.processing")
      expect(File.exist?(first)).to be false
      expect(described_class.claim_note_file(first)).to be_nil
    end

    it "lists a claimed note left by a crashed worker, and claims it again as is" do
      path = described_class.write_note(session.id, text: "left over", state_dir: tmpdir)
      claimed = described_class.claim_note_file(path)

      expect(described_class.find_new_note_files(session_dir)).to eq([claimed])
      expect(described_class.claim_note_file(claimed)).to eq(claimed)
    end

    it "ignores a half-written .tmp file" do
      FileUtils.mkdir_p(notes_dir)
      File.write(File.join(notes_dir, "20260101000000000000000-abc.json.tmp"), "{")
      expect(described_class.find_new_note_files(session_dir)).to be_empty
    end

    it "reads a claimed note with its id (the file name)" do
      path = described_class.write_note(session.id, text: "hello", source: "slack", from_session: "abc",
                                                    from_cwd: "/w", state_dir: tmpdir)
      note = described_class.read_note(described_class.claim_note_file(path))

      expect(note).to include(note_id: File.basename(path, ".json"), text: "hello", source: "slack",
                              from_session: "abc", from_cwd: "/w")
      expect(note[:created_at]).to be_a(String)
    end

    it "writes and reads an objectives note's payload and header" do
      payload = { "next" => 2, "items" => [{ "id" => "O1", "text" => "x", "status" => "active" }] }
      path = described_class.write_note(session.id, text: "O1 x", source: "objectives", objectives: payload, state_dir: tmpdir)

      expect(described_class.read_note(path)).to include(text: "O1 x", source: "objectives", objectives: payload,
                                                         header: Samagotchi::ContextNote::OBJECTIVES_HEADER)
    end

    it "gives a plain note neither key, and no key in its file" do
      path = described_class.write_note(session.id, text: "hello", state_dir: tmpdir)

      expect(described_class.read_note(path).keys).not_to include(:objectives, :header)
      expect(JSON.parse(File.read(path)).keys).not_to include("objectives")
    end

    it "reads nil for a broken or empty note file" do
      FileUtils.mkdir_p(notes_dir)
      broken = File.join(notes_dir, "20260101000000000000000-abc.json")
      File.write(broken, "{nope")
      expect(described_class.read_note(broken)).to be_nil
      File.write(broken, JSON.generate("text" => "  "))
      expect(described_class.read_note(broken)).to be_nil
    end

    it "reads a note's non-English text as UTF-8 under a locale that isn't" do
      path = described_class.write_note(session.id, text: "café — “Привет”", state_dir: tmpdir)
      saved = Encoding.default_external
      verbose = $VERBOSE
      $VERBOSE = nil # Encoding.default_external= warns
      begin
        Encoding.default_external = Encoding::EUC_JP
        expect(described_class.read_note(path)).to include(text: "café — “Привет”")
      ensure
        Encoding.default_external = saved
        $VERBOSE = verbose
      end
    end
  end
end
