# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session_protection"
require "samagotchi/schedules"
require "samagotchi/session_retention"
require "samagotchi/session_chain/delete"
require "samagotchi/session_chain/delete_preview"

RSpec.describe Samagotchi::SessionProtection do
  let(:root) { Dir.mktmpdir("session-protection-spec") }
  let(:sessions_dir) { File.join(root, "sessions").tap { |path| FileUtils.mkdir_p(path) } }
  let(:schedules) { Samagotchi::Schedules.new(state_dir: sessions_dir) }

  after { FileUtils.rm_rf(root) }

  def saved_session(continues: nil)
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
    session.continues = continues
    session.save(state_dir: sessions_dir)
    session
  end

  def every_hour = Samagotchi::Schedules.recurrence(every: "1h")

  def edit_file
    data = JSON.parse(File.read(schedules.path))
    yield data.fetch("schedules")
    File.write(schedules.path, JSON.generate(data))
  end

  describe "the schedule protector" do
    # anchor ← head ← target: the schedule stores anchor and head; its
    # target resolves to the chain's latest link.
    let!(:anchor) { saved_session }
    let!(:head) { saved_session(continues: anchor.id) }
    let!(:target) { saved_session(continues: head.id) }
    let!(:other) { saved_session }
    let!(:entry) do
      schedules.add(target: anchor.id, prompt: "Audit", recurrence: every_hour).tap do
        edit_file { |list| list.first["head"] = head.id }
      end
    end

    it "holds an enabled schedule's anchor, head and resolved target, and nothing else" do
      expect(described_class.protected_ids(state_dir: sessions_dir)).to contain_exactly(anchor.id, head.id, target.id)
    end

    it "answers a link's hold with :scheduled and the schedule id, for the anchor, the head and the target" do
      [anchor, head, target].each do |session|
        expect(described_class.hold(session.id, state_dir: sessions_dir))
          .to eq(described_class::Hold.new(session_id: session.id, reason: :scheduled, ref: entry.id))
      end
      expect(described_class.hold(other.id, state_dir: sessions_dir)).to be_nil
    end

    it "answers a chain's hold with :chain_scheduled for any link of the chain" do
      expect(described_class.chain_hold(target.id, state_dir: sessions_dir))
        .to eq(described_class::Hold.new(session_id: target.id, reason: :chain_scheduled, ref: entry.id))
      expect(described_class.chain_hold(other.id, state_dir: sessions_dir)).to be_nil
    end

    it "holds nothing for a disabled schedule" do
      schedules.disable(entry.id)

      expect(described_class.protected_ids(state_dir: sessions_dir)).to be_empty
      expect(described_class.hold(anchor.id, state_dir: sessions_dir)).to be_nil
      expect(described_class.hold(target.id, state_dir: sessions_dir)).to be_nil
      expect(described_class.chain_hold(target.id, state_dir: sessions_dir)).to be_nil
    end

    it "names the schedule whose anchor or head a session is before one whose target it is" do
      # +entry+ resolves to +target+ and sorts first; +own+ is anchored on it.
      own = schedules.add(target: target.id, prompt: "Own", recurrence: every_hour)
      edit_file do |list|
        list.find { |row| row["id"] == entry.id }["next_due"] = "2000-01-01T00:00:00Z"
        list.find { |row| row["id"] == own.id }["next_due"] = "2999-01-01T00:00:00Z"
      end
      expect(schedules.entries.first.id).to eq(entry.id)

      expect(described_class.hold(target.id, state_dir: sessions_dir).ref).to eq(own.id)
      expect(described_class.holds([target.id], state_dir: sessions_dir)[target.id].ref).to eq(own.id)
    end

    describe ".holds, a batch's #hold" do
      def listings
        count = 0
        allow(Samagotchi::Session).to receive(:list).and_wrap_original do |original, **options|
          count += 1
          original.call(**options)
        end
        yield
        count
      end

      it "answers each id as #hold does, over one read of the schedules and one session listing" do
        # A schedule on an archived link nobody continues: resolving it
        # reaches the walker's anchor heads.
        lone = saved_session
        schedules.add(target: lone.id, prompt: "Lone", recurrence: every_hour)
        Samagotchi::ArchiveStore.archive(lone.id, state_dir: sessions_dir)
        ids = [other, target, head, anchor].map(&:id)
        each = ids.to_h { |id| [id, described_class.hold(id, state_dir: sessions_dir)] }.compact
        allow(Samagotchi::Schedules).to receive(:new).and_call_original
        held = nil

        count = listings { held = described_class.holds(ids, state_dir: sessions_dir) }

        expect(held).to eq(each)
        expect(held.keys).to contain_exactly(anchor.id, head.id, target.id)
        expect(count).to eq(1)
        # The protector's own Schedules: its Links is given the anchor heads
        # (a second Schedules would read the file again).
        expect(Samagotchi::Schedules).to have_received(:new).once
      end

      it "words a prune's hold for the link or for a delegate under it, as before" do
        link = saved_session
        delegate = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        delegate.parent_id = link.id
        delegate.save(state_dir: sessions_dir)
        on_delegate = schedules.add(target: delegate.id, prompt: "Delegate", recurrence: every_hour)
        [link, delegate].each { |session| Samagotchi::ArchiveStore.archive(session.id, state_dir: sessions_dir) }

        expect(schedules.send(:prune_hold, link.id))
          .to eq("its delegate #{delegate.id[0, 8]}: this session is the target of an enabled schedule; " \
                 "cancel it with chi schedule cancel #{on_delegate.id}")
        on_link = schedules.add(target: target.id, prompt: "Link", recurrence: every_hour)
        edit_file { |list| list.find { |row| row["id"] == on_link.id }["anchor"] = link.id }
        expect(schedules.send(:prune_hold, link.id))
          .to eq("this session is the target of an enabled schedule; cancel it with chi schedule cancel #{on_link.id}")
      end

      it "keeps a link's hold apart from a chain's: a link between head and target is held only as the chain" do
        middle = saved_session(continues: head.id)
        edit_file { |list| list.first["head"] = middle.id }
        File.write(Samagotchi::Session.session_file(target.id, state_dir: sessions_dir),
                   JSON.generate(JSON.parse(File.read(Samagotchi::Session.session_file(target.id, state_dir: sessions_dir)))
                                     .merge("continues" => middle.id)))
        between = head

        expect(described_class.holds([between.id], state_dir: sessions_dir)).to eq({})
        expect(described_class.hold(between.id, state_dir: sessions_dir)).to be_nil
        expect(described_class.chain_hold(between.id, state_dir: sessions_dir)).to have_attributes(reason: :chain_scheduled)
      end

      it "lists no session with a snapshot given, its sessions walked: the batch, a link's and a chain's hold" do
        ids = [other, target, head, anchor].map(&:id)
        each = described_class.holds(ids, state_dir: sessions_dir)
        snapshot = Samagotchi::SessionManager.snapshot(state_dir: sessions_dir)

        count = listings do
          expect(described_class.holds(ids, state_dir: sessions_dir, snapshot: snapshot)).to eq(each)
          expect(described_class.hold(target.id, state_dir: sessions_dir, snapshot: snapshot)&.ref).to eq(entry.id)
          expect(described_class.chain_hold(head.id, state_dir: sessions_dir, snapshot: snapshot)&.ref).to eq(entry.id)
        end

        expect(count).to eq(0)
      end

      it "lists no session for a batch of anchors and heads" do
        expect(listings { described_class.holds([anchor.id, head.id], state_dir: sessions_dir) }).to eq(0)
      end

      it "asks no protector for no ids" do
        allow(Samagotchi::Schedules).to receive(:new).and_call_original

        expect(described_class.holds([], state_dir: sessions_dir)).to eq({})
        expect(Samagotchi::SessionChain::Delete.precheck!([], sessions_dir)).to be_nil
        expect(Samagotchi::Schedules).not_to have_received(:new)
      end

      it "keeps a batch delete's per-id order: the first id's refusal, a schedule's or a one-turn run's" do
        tui = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(other.id, state_dir: sessions_dir), kind: "tui")
        precheck = ->(ids) { Samagotchi::SessionChain::Delete.precheck!(ids, sessions_dir) }

        expect { precheck.call([other.id, target.id]) }
          .to raise_error(Samagotchi::SessionManager::OwnedByTUI) { |e| expect(e.session_id).to eq(other.id) }
        expect { precheck.call([target.id, other.id]) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) do |e|
          expect(e).to have_attributes(session_id: target.id, reason: :scheduled, schedule_id: entry.id)
          expect(e.message).to start_with("its delegate #{target.id[0, 8]} is the target of an enabled schedule")
        end
      ensure
        tui&.release
      end
    end
  end

  describe "a protector that raises" do
    let(:failing) do
      Class.new do
        def protected_ids = raise("failed")
        def hold(_id, snapshot: nil) = raise("failed")
        def chain_hold(_id, snapshot: nil) = raise("failed")
        def holds(_ids, snapshot: nil) = raise("failed")
      end.new
    end

    before { allow(Samagotchi::Log).to receive(:warn) }

    it "raises from every question when its method raises a non-Unreadable error" do
      stub_const("#{described_class}::PROTECTORS", { schedule: ->(_dir) { failing } })

      expect { described_class.protected_ids(state_dir: sessions_dir) }.to raise_error(RuntimeError, "failed")
      expect { described_class.holds(["abc"], state_dir: sessions_dir) }.to raise_error(RuntimeError, "failed")
      expect { described_class.hold("abc", state_dir: sessions_dir) }.to raise_error(RuntimeError, "failed")
      expect { described_class.chain_hold("abc", state_dir: sessions_dir) }.to raise_error(RuntimeError, "failed")
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:worker, "protector_failed", hash_including(protector: :schedule, sid: "abc", error: "RuntimeError")).twice
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:worker, "protector_failed", hash_including(protector: :schedule, sid: nil, error: "RuntimeError")).twice
    end

    it "raises from every question when building it raises" do
      stub_const("#{described_class}::PROTECTORS", { schedule: ->(_dir) { raise ArgumentError, "no dir" } })

      expect { described_class.protected_ids(state_dir: sessions_dir) }.to raise_error(ArgumentError, "no dir")
      expect { described_class.holds(["abc"], state_dir: sessions_dir) }.to raise_error(ArgumentError)
      expect { described_class.hold("abc", state_dir: sessions_dir) }.to raise_error(ArgumentError)
      expect { described_class.chain_hold("abc", state_dir: sessions_dir) }.to raise_error(ArgumentError)
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:worker, "protector_failed", hash_including(protector: :schedule, error: "ArgumentError")).exactly(4).times
    end
  end

  describe "an unreadable schedules.json" do
    let!(:plain) { saved_session }
    let!(:delegate) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").tap do |child|
        child.parent_id = plain.id
        child.delegate = true
        child.save(state_dir: sessions_dir)
      end
    end
    let(:words) { /\Aschedules\.json is unreadable \(.+\): fix or remove it before deleting sessions\z/ }

    before { allow(Samagotchi::Log).to receive(:warn) }

    def on_disk?(session) = File.exist?(Samagotchi::Session.session_file(session.id, state_dir: sessions_dir))

    shared_examples "fails closed" do
      it "makes every question raise in its words, logging nothing itself (the caller logs it)" do
        expect { described_class.protected_ids(state_dir: sessions_dir) }.to raise_error(described_class::Unreadable, words)
        expect { described_class.hold(plain.id, state_dir: sessions_dir) }.to raise_error(described_class::Unreadable, words)
        expect { described_class.chain_hold(plain.id, state_dir: sessions_dir) }
          .to raise_error(described_class::Unreadable, words)
        expect { described_class.holds([plain.id, delegate.id], state_dir: sessions_dir) }
          .to raise_error(described_class::Unreadable, words)
        expect(Samagotchi::Log).not_to have_received(:warn)
      end

      it "skips the retention sweep's deletes once per interval, one log record, the saved runs still swept" do
        expect { Samagotchi::SessionRetention.apply(state_dir: sessions_dir, days: 0, max_count: 0, any_age: true) }
          .to raise_error(described_class::Unreadable, words)
        allow(Samagotchi::SessionRetention).to receive(:sweep_runs).and_call_original
        marker = File.join(sessions_dir, Samagotchi::SessionRetention::MARKER)

        expect(Samagotchi::SessionRetention.sweep_if_due(state_dir: sessions_dir)).to be_nil
        expect(Samagotchi::SessionRetention.sweep_if_due(state_dir: sessions_dir)).to be_nil

        expect(Samagotchi::Log).to have_received(:warn).once
        expect(Samagotchi::Log).to have_received(:warn).with(:worker, "retention_skipped", hash_including(msg: match(words)))
        expect(Samagotchi::SessionRetention).to have_received(:sweep_runs).once
        expect(File).to exist(marker)
        expect([plain, delegate].map { |session| on_disk?(session) }).to eq([true, true])
      end

      it "refuses a link's, a delegate's and a chain's delete with that one message, and the sheet shows it" do
        manager = Samagotchi::SessionManager
        refused = lambda do |error|
          expect(error).to have_attributes(reason: :protection_unreadable, schedule_id: nil)
          expect(error.message).to match(words)
        end

        expect { manager.delete_session(plain.id, state_dir: sessions_dir, stop: true, revive_previous: true) }
          .to raise_error(manager::DeleteRefused, &refused)
        expect { manager.delete_session(delegate.id, state_dir: sessions_dir) }.to raise_error(manager::DeleteRefused, &refused)
        expect { manager.delete_chain(plain.id, state_dir: sessions_dir, stop: true) }.to raise_error(manager::DeleteRefused, &refused)
        # The delegate that would go with its parent is refused in the same words.
        expect { Samagotchi::SessionChain::Delete.precheck!([delegate.id], sessions_dir) }
          .to raise_error(manager::DeleteRefused, &refused)
        # A batch: refused against its first id, every id refused (fail-closed).
        [[delegate.id, plain.id], [plain.id, delegate.id]].each do |ids|
          expect { Samagotchi::SessionChain::Delete.precheck!(ids, sessions_dir) }
            .to raise_error(manager::DeleteRefused) { |e| expect(e.session_id).to eq(ids.first) }
          check = manager.protection_check(ids, sessions_dir)
          ids.each { |id| expect { check.call(id) }.to raise_error(manager::DeleteRefused, &refused) }
        end
        # The delete sheet (a session in no chain: its link choice).
        shown = Samagotchi::SessionChain::Delete::Preview.call(plain.id, state_dir: sessions_dir)
        expect(shown.dig(:link, :refusal)).to include(reason: "protection_unreadable", message: match(words))
        expect([plain, delegate].map { |session| on_disk?(session) }).to eq([true, true])
        # A prune's hold names the link it would delete, not a delegate.
        Samagotchi::ArchiveStore.archive(plain.id, state_dir: sessions_dir)
        Samagotchi::ArchiveStore.archive(delegate.id, state_dir: sessions_dir)
        expect(schedules.send(:prune_hold, plain.id)).to match(words)
      end
    end

    context "when it is not JSON" do
      before { File.write(schedules.path, "{not json") }

      it_behaves_like "fails closed"

      it "leaves the tick refusing as it does today" do
        expect { schedules.tick }.to raise_error(Samagotchi::Schedules::Corrupt, /not readable JSON/)
      end
    end

    context "when it is not a schedules document" do
      before { File.write(schedules.path, JSON.generate({ "version" => 1, "schedules" => "nope" })) }

      it_behaves_like "fails closed"
    end

    context "when its schedules member is not a list" do
      before { File.write(schedules.path, JSON.generate({ "version" => 1, "schedules" => {} })) }

      it_behaves_like "fails closed"
    end

    context "when chi can't open it (a directory in its place)" do
      before { FileUtils.mkdir_p(schedules.path) }

      it_behaves_like "fails closed"
    end

    context "when one entry can't be read" do
      let!(:good) { schedules.add(target: delegate.id, prompt: "Other", recurrence: every_hour) }
      let!(:bad) do
        schedules.add(target: other_session.id, prompt: "Audit", recurrence: every_hour).tap do |entry|
          edit_file { |list| list.find { |row| row["id"] == entry.id }.delete("prompt") }
        end
      end
      let(:other_session) { saved_session }
      let(:words) do
        /\Aschedule entry #{bad.id} in schedules\.json is unreadable \(lacks prompt\): chi schedule cancel #{bad.id}, or fix the file, before deleting sessions\z/
      end

      it_behaves_like "fails closed"

      it "leaves the tick reading the rest as it does today" do
        expect(schedules.tick.outcomes).to be_empty
      end

      it "is dropped by chi schedule cancel <id>, after which deletes work again" do
        expect { Samagotchi::SessionManager.delete_session(plain.id, state_dir: sessions_dir) }
          .to raise_error(Samagotchi::SessionManager::DeleteRefused, words)

        expect(schedules.cancel(bad.id)).not_to be_nil
        expect(schedules.cancel(bad.id)).to be_nil

        expect(described_class.protected_ids(state_dir: sessions_dir)).to include(delegate.id)
        expect(Samagotchi::SessionManager.delete_session(plain.id, state_dir: sessions_dir, stop: true)[:id]).to eq(plain.id)
        expect(schedules.lookup(good.id)).not_to be_nil
      end
    end

    it "is no schedules when the file is missing" do
      expect(File.exist?(schedules.path)).to be(false)
      expect(described_class.protected_ids(state_dir: sessions_dir)).to be_empty
      expect(described_class.hold(plain.id, state_dir: sessions_dir)).to be_nil
      expect(Samagotchi::SessionManager.delete_session(delegate.id, state_dir: sessions_dir)[:id]).to eq(delegate.id)
    end
  end
end
