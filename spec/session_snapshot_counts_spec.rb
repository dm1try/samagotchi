# frozen_string_literal: true

require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/session_continue"
require "samagotchi/session_chain/delete"
require "samagotchi/session_chain/delete_preview"
require "samagotchi/schedules"

# How many times each operation lists the sessions (Session.list): one
# SessionManager.snapshot per stretch (docs/architecture.md, Snapshot), the
# worst case each (an enabled schedule elsewhere, a delegate that goes, a
# three-link chain). The sessions dir is nested under a root of its own:
# schedules.json sits in its parent, so no two examples share one.
RSpec.describe "Session.list per operation" do
  let(:manager) { Samagotchi::SessionManager }
  let(:root) { Dir.mktmpdir("snapcount") }
  let(:tmpdir) { File.join(root, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:folder) { Dir.mktmpdir("snapcount-folder") }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  after do
    FileUtils.rm_rf(root)
    FileUtils.rm_rf(folder)
  end

  def make(parent: nil, continues: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:gemma-small", working_directory: folder,
                                    parent_id: parent&.id, delegate: !parent.nil?, continues: continues&.id).tap do |s|
      s.first_preview = "p"
      s.messages = [{ role: "user", content: "p" }, { role: "assistant", content: "ok" }]
      s.save(state_dir: tmpdir)
    end
  end

  def dir_of(id) = Samagotchi::Session.session_dir(id, state_dir: tmpdir)

  # A continue whose new link's worker never starts (Process.spawn is
  # stubbed): its starting marker goes, as a started worker's would.
  def continue(ref)
    Samagotchi::SessionContinue.run(ref, state_dir: tmpdir, recap_wait: 0).tap do |link|
      FileUtils.rm_f(File.join(dir_of(link.id), Samagotchi::StartingMarker::FILE))
    end
  end

  def listings
    count = 0
    allow(Samagotchi::Session).to receive(:list).and_wrap_original do |original, **options|
      count += 1
      original.call(**options)
    end
    yield
    count
  ensure
    allow(Samagotchi::Session).to receive(:list).and_call_original
  end

  def schedule_elsewhere
    Samagotchi::Schedules.new(state_dir: tmpdir).add(target: make.id, prompt: "x", recurrence: { "every" => "1h" })
  end

  # a → b → c, each link with a finished delegate (its continue archives it).
  def three_links
    a = make
    make(parent: a)
    b = continue(a.id)
    make(parent: b)
    c = continue(b.id)
    make(parent: c)
    [a, b, c]
  end

  describe "a continue" do
    before { schedule_elsewhere }

    it "lists twice: one snapshot before the lock, one under it" do
      _, _, c = three_links

      expect(listings { continue(c.id) }).to eq(2)
    end

    it "lists twice for last:<id> too: the resolve shares the try's snapshot" do
      a, = three_links

      expect(listings { continue("last:#{a.id}") }).to eq(2)
    end
  end

  describe "a delete" do
    [false, true].each do |scheduled|
      context(scheduled ? "with an enabled schedule elsewhere" : "with no schedule") do
        before { schedule_elsewhere if scheduled }

        it "lists #{scheduled ? 3 : 2} times for the newest link: one snapshot before the locks, one under them" do
          _, _, c = three_links

          count = listings do
            manager.delete_session(c.id, state_dir: tmpdir, stop: true, revive_previous: true, refuse_continuing: true)
          end

          # The link's protection check lists for itself, only with a schedule.
          expect(count).to eq(scheduled ? 3 : 2)
        end

        it "lists #{scheduled ? 4 : 2} times for a three-link chain: one snapshot per plan and its checks" do
          _, _, c = three_links

          # The delegates' protection after the settle wait lists for itself,
          # only with a schedule: once per check.
          expect(listings { manager.delete_chain(c.id, state_dir: tmpdir, stop: true) }).to eq(scheduled ? 4 : 2)
        end

        it "lists #{scheduled ? "twice for a chained sheet (once solo)" : "once for the delete sheet, chained or not"}" do
          _, _, c = three_links
          solo = make
          make(parent: solo)

          expect(listings { Samagotchi::SessionChain::Delete::Preview.call(c.id, state_dir: tmpdir) }).to eq(scheduled ? 2 : 1)
          expect(listings { Samagotchi::SessionChain::Delete::Preview.call(solo.id, state_dir: tmpdir) }).to eq(1)
        end
      end
    end

    # A schedule's target moves to a delegate that would go while the
    # chain's check waits out a link's owner lock (OwnerLock.settled): the
    # delegates' protection reads after the wait, not the plan's snapshot.
    it "checks the delegates' protection after the settle wait, not over the plan's snapshot" do
      _, _, c = three_links
      target = make
      Samagotchi::Schedules.new(state_dir: tmpdir).add(target: target.id, prompt: "x", recurrence: { "every" => "1h" })
      delegate = make(parent: c)
      snapshot = manager.snapshot(state_dir: tmpdir)
      plan = Samagotchi::SessionChain::Delete.chain_plan(c.id, state_dir: tmpdir, snapshot: snapshot)
      expect(plan.delegates.values.flat_map(&:delete)).to include(delegate.id)
      moved = false
      allow(Samagotchi::OwnerLock).to receive(:settled).and_wrap_original do |original, *args, **options|
        unless moved
          moved = true
          delegate.continues = target.id
          delegate.save(state_dir: tmpdir)
        end
        original.call(*args, **options)
      end

      expect { Samagotchi::SessionChain::Delete.check_chain!(plan, tmpdir, stop: true, snapshot: snapshot) }
        .to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
          expect([e.session_id, e.reason]).to eq([delegate.id, :scheduled])
        }
    end

    it "lists nothing for delete_resolved with no schedule" do
      session = make

      expect(listings { manager.delete_resolved(session.id, state_dir: tmpdir) }).to eq(0)
    end

    # A crashed continue of the newest link a (p → a): a archived, its intent
    # naming a successor never saved. The snapshot repairs before it lists,
    # so the plan before the locks already undoes p → a (a unarchived).
    it "plans from the repaired listing before the locks: the previous link's lock is taken up front" do
      p = make
      a = continue(p.id)
      Samagotchi::ArchiveStore.archive(a.id, state_dir: tmpdir)
      Samagotchi::ContinueIntent.write(File.join(dir_of(a.id), Samagotchi::ContinueIntent::FILE),
                                       successor_id: SecureRandom.uuid, previously_archived: [], archived_ids: [a.id])
      locked = []
      allow(Samagotchi::SessionChain::Delete).to receive(:under_locks).and_wrap_original do |original, ids, *args, &block|
        locked << ids
        original.call(ids, *args, &block)
      end

      result = manager.delete_session(a.id, state_dir: tmpdir, stop: true, revive_previous: true, refuse_continuing: true)

      expect(locked.first).to contain_exactly(a.id, p.id)
      expect(result[:unarchived]).to include(p.id)
    end
  end

  describe "freshness of a continue" do
    # A successor of +previous+ saved right after the try's snapshot was
    # made: the first load of +previous+ in the try saves it.
    def successor_saved_after_snapshot(previous)
      saved = nil
      allow(Samagotchi::Session).to receive(:load).and_wrap_original do |original, id, **options|
        saved ||= make(continues: previous) if id == previous.id
        original.call(id, **options)
      end
      -> { saved }
    end

    it "refuses a plain continue under the lock, naming a successor saved after its snapshot" do
      previous = make
      saved = successor_saved_after_snapshot(previous)
      allow(Samagotchi::SessionContinue).to receive(:recap_before_archive)

      expect { continue(previous.id) }.to raise_error(Samagotchi::SessionContinue::Refused) { |e|
        expect([e.reason, e.ids]).to eq([:continued, [saved.call.id]])
      }
      # Missed before the lock (its snapshot was made first): the recap was asked.
      expect(Samagotchi::SessionContinue).to have_received(:recap_before_archive).once
    end

    it "follows a successor saved after its snapshot to the chain's new end with last:<id>" do
      previous = make
      saved = successor_saved_after_snapshot(previous)
      allow(Samagotchi::SessionContinue).to receive(:recap_before_archive)

      link = continue("last:#{previous.id}")

      expect(link.continues).to eq(saved.call.id)
      # Missed before the first try's lock, followed under it: two tries, two recaps.
      expect(Samagotchi::SessionContinue).to have_received(:recap_before_archive).twice
    end

    it "sees a successor saved during the recap under the lock, and follows it with last:<id>" do
      previous = make
      saved = nil
      allow(Samagotchi::SessionContinue).to receive(:recap_before_archive) do |id, *|
        saved ||= make(continues: previous) if id == previous.id
      end

      link = continue("last:#{previous.id}")

      expect(link.continues).to eq(saved.id)
    end

    it "makes a new snapshot for each try of last:<id>" do
      previous = make
      snapshots = []
      allow(manager).to(receive(:snapshot).and_wrap_original { |original, **options| original.call(**options).tap { |s| snapshots << s } })
      tries = 0
      allow(Samagotchi::SessionContinue).to receive(:with_lock).and_wrap_original do |original, ids, *args, **options, &block|
        tries += 1
        raise Samagotchi::SessionTransition::Busy, ids.first if tries == 1

        original.call(ids, *args, **options, &block)
      end

      count = listings { continue("last:#{previous.id}") }

      # Try one: its snapshot, the lock busy. Try two: its own, then the one under the lock.
      expect(snapshots.size).to eq(3)
      expect(snapshots.uniq(&:object_id).size).to eq(3)
      expect(count).to eq(3)
    end
  end
end
