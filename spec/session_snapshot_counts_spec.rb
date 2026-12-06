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
