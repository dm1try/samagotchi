# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"

require "samagotchi/web/last_ask"
require "samagotchi/last_forward"
require "samagotchi/session_inbox"
require "samagotchi/session"
require "samagotchi/archive_store"

# The thin client's `last` (Web::LastAsk): the session an owner's ask last
# went to, kept in one small file beside the sessions folder, and the
# fallback when it is gone.
RSpec.describe Samagotchi::Web::LastAsk do
  around do |example|
    Dir.mktmpdir("last-ask") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  let(:state_dir) { File.join(@tmp, "samagotchi", "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }

  def make(updated_at: Time.now, **fields)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: @tmp, test_run: false).tap do |s|
      fields.each { |key, value| s.public_send(:"#{key}=", value) }
      s.save(state_dir: state_dir)
      data = JSON.parse(File.read(Samagotchi::Session.session_file(s.id, state_dir: state_dir)))
      File.write(Samagotchi::Session.session_file(s.id, state_dir: state_dir),
                 JSON.generate(data.merge("updated_at" => updated_at.iso8601(3))))
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end

  describe ".record and .recorded" do
    it "keeps one id beside the sessions folder, written whole, readable by the owner only" do
      id = make.id
      described_class.record(id, state_dir: state_dir, at: Time.utc(2026, 11, 28))

      path = described_class.path(state_dir: state_dir)
      expect(path).to eq(File.join(@tmp, "samagotchi", "last_ask.json"))
      expect(JSON.parse(File.read(path))).to eq("session_id" => id, "at" => "2026-11-28T00:00:00.000Z")
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(Dir.glob(File.join(@tmp, "samagotchi", "*.tmp"))).to be_empty
      expect(described_class.recorded(state_dir: state_dir)).to eq(id)
    end

    it "reads nothing from a missing, corrupt or foreign file" do
      expect(described_class.recorded(state_dir: state_dir)).to be_nil
      path = described_class.path(state_dir: state_dir)
      File.write(path, "{not json")
      expect(described_class.recorded(state_dir: state_dir)).to be_nil
      File.write(path, JSON.generate("session_id" => "../etc"))
      expect(described_class.recorded(state_dir: state_dir)).to be_nil
      File.write(path, JSON.generate(%w[a b]))
      expect(described_class.recorded(state_dir: state_dir)).to be_nil
    end

    it "never fails the ask: a write that can't happen is logged" do
      id = make.id
      allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::EACCES)
      expect(Samagotchi::Log).to receive(:warn).with(:web, "last_ask_write_failed", hash_including(:msg))
      expect { described_class.record(id, state_dir: state_dir) }.not_to raise_error
    end
  end

  describe ".heard" do
    let(:id) { make.id }
    let(:now) { Time.utc(2027, 1, 1, 12) }

    def heard(at = now) = described_class.heard(state_dir: state_dir, now: at)&.then { |h| [h.session, h.question] }

    before { described_class.hear(id, "q1", state_dir: state_dir, at: now) }

    it "is the question the newest answer asked, for half an hour" do
      expect(heard).to eq([id, "q1"])
      expect(heard(now + (30 * 60))).to eq([id, "q1"])
      expect(heard(now + (30 * 60) + 1)).to be_nil
      expect(heard(now - 1)).to be_nil # a clock set back tells nothing

      described_class.hear(id, nil, state_dir: state_dir, at: now)
      expect(heard).to be_nil
    end

    it "ends with a new ask, in any session, and stays over a retry; neither loses the other's half" do
      described_class.record(id, state_dir: state_dir, retried: true)
      expect(heard).to eq([id, "q1"])
      expect(described_class.recorded(state_dir: state_dir)).to eq(id)
      described_class.record(make.id, state_dir: state_dir)
      expect(heard).to be_nil
    end

    it "is nothing when the file holds something else" do
      ["x", { "session" => "../etc", "question" => "q1", "at" => now.iso8601 }, { "session" => id, "question" => 1, "at" => now.iso8601 },
       { "session" => id, "question" => "q1" }].each do |kept|
        File.write(described_class.path(state_dir: state_dir), JSON.generate("session_id" => id, "heard" => kept))
        expect(heard).to be_nil
      end
    end
  end

  describe ".remember and .sent" do
    def sent(turn) = described_class.sent(turn, state_dir: state_dir)

    it "keeps where a request_id's words went and as what, over new asks" do
      a = make.id
      ask = described_class::Sent.new(session: a)
      answer = described_class::Sent.new(session: a, question: "q1", token: "w1.x", went: false)
      described_class.remember("t1", ask, state_dir: state_dir)
      described_class.remember("t2", answer, state_dir: state_dir)
      described_class.record(make.id, state_dir: state_dir)
      expect([sent("t1"), sent("t2"), sent("t3")]).to eq([ask, answer, nil])
    end

    it "keeps the last twenty; an ask without a request_id leaves none" do
      a = described_class::Sent.new(session: make.id)
      described_class.remember(nil, a, state_dir: state_dir)
      expect(File).not_to exist(described_class.path(state_dir: state_dir))
      21.times { |n| described_class.remember("t#{n}", a, state_dir: state_dir) }
      expect([sent("t0"), sent("t1"), sent("t20")]).to eq([nil, a, a])
    end

    it "loses no write of two asks at the same moment" do
      a = described_class::Sent.new(session: make.id)
      Array.new(10) { |n| Thread.new { described_class.remember("t#{n}", a, state_dir: state_dir) } }.each { |writing| join!(writing, "a write") }
      expect(Array.new(10) { |n| sent("t#{n}") }).to all(eq(a))
    end
  end

  describe ".target" do
    it "is the session a request_id went to, also when another was asked since" do
      a = make
      b = make
      described_class.remember("t1", described_class::Sent.new(session: a.id), state_dir: state_dir)
      described_class.record(b.id, state_dir: state_dir)
      expect(described_class.target(state_dir: state_dir, turn: "t1")).to eq(a.id)
      expect(described_class.target(state_dir: state_dir, turn: "t2")).to eq(b.id)
    end

    it "is the recorded session while it is there" do
      a = make
      make
      described_class.record(a.id, state_dir: state_dir)
      expect(described_class.target(state_dir: state_dir)).to eq(a.id)
    end

    it "keeps a continued session's id (the ask follows the chain to its newest link)" do
      old = make
      Samagotchi::ArchiveStore.archive(old.id, state_dir: state_dir)
      make(continues: old.id)
      described_class.record(old.id, state_dir: state_dir)
      expect(described_class.target(state_dir: state_dir)).to eq(old.id)
    end

    it "falls back for an archived session nothing continues, and for a deleted one" do
      newest = make(updated_at: Time.now - 60)
      archived = make
      Samagotchi::ArchiveStore.archive(archived.id, state_dir: state_dir)
      described_class.record(archived.id, state_dir: state_dir)
      expect(described_class.target(state_dir: state_dir)).to eq(newest.id)

      gone = make
      described_class.record(gone.id, state_dir: state_dir)
      File.delete(Samagotchi::Session.session_file(gone.id, state_dir: state_dir))
      expect(described_class.target(state_dir: state_dir)).to eq(newest.id)
    end

    it "falls back to the newest of the owner's own sessions: no scratch, delegate, agent-driven, test or archived one" do
      now = Time.now
      mine = make(updated_at: now - 300)
      make(updated_at: now - 400)
      make(updated_at: now - 10, scratch: true)
      make(updated_at: now - 20, delegate: true, parent_id: mine.id)
      make(updated_at: now - 30, driver: "agent:claude")
      make(updated_at: now - 40, test_run: true)
      make(updated_at: now - 50).tap { |s| Samagotchi::ArchiveStore.archive(s.id, state_dir: state_dir) }

      expect(described_class.target(state_dir: state_dir)).to eq(mine.id)
    end

    it "falls back past a broken session (a listing shows it as damaged): an ask can't run there" do
      mine = make(updated_at: Time.now - 300)
      broken = make(updated_at: Time.now - 10)
      damage_saved_messages(broken.id, state_dir: state_dir)

      expect(described_class.target(state_dir: state_dir)).to eq(mine.id)
    end

    describe "after the recorded session forwarded a message" do
      let(:asked_at) { Time.now - 60 }
      let(:asked) { make }
      let(:target) { make(updated_at: Time.now - 300) }

      def forwarded(from: asked, to: target, at: asked_at + 10)
        Samagotchi::LastForward.record(from: from.id, to: to.id, state_dir: state_dir, at: at)
      end

      def last(**) = described_class.target(state_dir: state_dir, **)

      it "is where that message went, when it was forwarded since the last ask came" do
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at)
        forwarded
        expect(last).to eq(target.id)

        forwarded(at: asked_at - 1)
        expect(last).to eq(asked.id)
        forwarded(from: make)
        expect(last).to eq(asked.id)
      end

      it "stays with a record of an older chi web, which has no asked_at" do
        described_class.record(asked.id, state_dir: state_dir)
        forwarded(at: Time.now + 60)
        expect(last).to eq(asked.id)
      end

      it "keeps the target's id when it was continued, and stays when it is archived or gone" do
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at)
        forwarded
        Samagotchi::ArchiveStore.archive(target.id, state_dir: state_dir)
        expect(last).to eq(asked.id)
        newer = make(continues: target.id)
        expect(last).to eq(target.id)
        File.delete(Samagotchi::Session.session_file(newer.id, state_dir: state_dir))
        File.delete(Samagotchi::Session.session_file(target.id, state_dir: state_dir))
        expect(last).to eq(asked.id)
      end

      it "stays for a turn the recorded session ran already: a retry never runs the message a second time" do
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at)
        forwarded
        Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(asked.id, state_dir: state_dir), "sent on", enqueued_id: "E")
        expect(last(turn: "E")).to eq(asked.id)
        expect(last(turn: "F")).to eq(target.id)
      end

      it "follows by the newest ask of that session; a retried one doesn't count as new" do
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at)
        forwarded
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at + 20, retried: true)
        expect(last).to eq(target.id)
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at + 20)
        expect(last).to eq(asked.id)
        described_class.record(asked.id, state_dir: state_dir, asked_at: asked_at) # the older ask, answered last
        expect(last).to eq(asked.id)
      end
    end

    it "is nil with no session to ask" do
      make(scratch: true)
      expect(described_class.target(state_dir: state_dir)).to be_nil
    end
  end
end
