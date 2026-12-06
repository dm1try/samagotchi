# frozen_string_literal: true

require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/session_manager"
require "samagotchi/session_continue"
require "samagotchi/schedules"

# SessionManager.snapshot: one listing per operation stretch, the repair
# before it, every view from it.
RSpec.describe Samagotchi::SessionManager::Snapshot do
  let(:manager) { Samagotchi::SessionManager }
  # Nested: schedules.json sits in the sessions dir's parent.
  let(:root) { Dir.mktmpdir("snapshot") }
  let(:tmpdir) { File.join(root, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:clock) { [Time.utc(2026, 12, 6, 12)] }

  after { FileUtils.rm_rf(root) }

  def link(continues: nil, archived: false, parent: nil, test_run: false, now: nil)
    clock[0] += 1
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w", continues: continues,
                                    now: now || clock[0]).tap do |s|
      s.parent_id = parent&.id
      s.test_run = test_run
      s.save(state_dir: tmpdir)
      Samagotchi::ArchiveStore.archive(s.id, state_dir: tmpdir) if archived
    end
  end

  def set_updated_at(session, time)
    path = Samagotchi::Session.session_file(session.id, state_dir: tmpdir)
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("updated_at" => time)))
  end

  def remove(session)
    FileUtils.rm_rf(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir))
    FileUtils.rm_f(Samagotchi::Session.session_file(session.id, state_dir: tmpdir))
  end

  # Every listing the block makes.
  def listings
    count = 0
    allow(Samagotchi::Session).to receive(:list).and_wrap_original do |original, **options|
      count += 1
      original.call(**options)
    end
    yield
    count
  end

  # A chain a→b→c→d with b pruned (a, c archived) and a schedule anchored at
  # a whose head is d; d continued twice at one created_at (the fork tie),
  # the higher id updated last; a delegate moved by parent.json; a test run;
  # a chain archived to its end.
  def fixture
    a = link(archived: true)
    b = link(continues: a.id, archived: true)
    c = link(continues: b.id, archived: true)
    d = link(continues: c.id)
    tie_at = clock[0] + 10
    low, high = [link(continues: d.id, now: tie_at), link(continues: d.id, now: tie_at)].sort_by(&:id)
    set_updated_at(low, "2026-12-06T13:00:00Z")
    set_updated_at(high, "2026-12-06T14:00:00Z")
    remove(b)
    entry = Samagotchi::Schedules.new(state_dir: tmpdir).add(target: d.id, prompt: "x", recurrence: { "every" => "1h" })
    Samagotchi::Schedules.new(state_dir: tmpdir).send(:write_under_lock) do |file|
      file.entries.map! { |e| e.id == entry.id ? e.with(anchor: a.id, head: d.id) : e }
    end
    parent = link
    other = link
    child = link(parent: parent)
    Samagotchi::Session.reparent(child.id, to: other.id, from: parent.id, state_dir: tmpdir)
    test = link(test_run: true)
    retired = link(archived: true)
    retired_end = link(continues: retired.id, archived: true)
    { a: a, b: b, c: c, d: d, low: low, high: high, parent: parent, other: other, child: child, test: test,
      retired: retired, retired_end: retired_end }
  end

  def answers(walker, ids)
    ids.map do |id|
      [walker.latest(id), walker.first_live(id), walker.next_of(id), walker.chain(id), walker.root(id),
       walker.anchor_forward(id), walker.archived?(id), walker.gone?(id)]
    end
  end

  it "repairs an interrupted continue before its one listing" do
    order = []
    allow(Samagotchi::SessionContinue).to receive(:repair_interrupted).and_wrap_original do |original, **options|
      order << :repair
      original.call(**options)
    end
    allow(Samagotchi::Session).to receive(:list).and_wrap_original do |original, **options|
      order << :list
      original.call(**options)
    end

    manager.snapshot(state_dir: tmpdir)

    expect(order).to eq(%i[repair list])
  end

  it "lists once, and no view lists again" do
    f = fixture
    snapshot = nil

    count = listings do
      snapshot = manager.snapshot(state_dir: tmpdir)
      snapshot.links.latest(f[:a].id)
      snapshot.links.chain(f[:d].id)
      snapshot.fleet.descendant_ids(f[:other].id)
      snapshot.session(f[:d].id)
      snapshot.listed
      snapshot.sessions
    end

    expect(count).to eq(1)
  end

  it "walks the chains as a self-listing Links does: a pruned anchor, an archived end, the fork tie, a test run" do
    f = fixture
    ids = f.values.map(&:id) + ["0" * 32]

    expected = answers(Samagotchi::SessionChain::Links.new(state_dir: tmpdir), ids)
    expect(answers(manager.snapshot(state_dir: tmpdir).links, ids)).to eq(expected)
    # The anchor bridges to the schedule's head; the tie goes to the lower id.
    expect(expected.first.first).to eq(f[:low].id)
    expect(manager.snapshot(state_dir: tmpdir).links.next_of(f[:d].id)).to eq(f[:low].id)
    # The archived end: first_live goes to it, archived.
    expect(expected[ids.index(f[:retired].id)].values_at(1, 6)).to eq([f[:retired_end].id, true])
  end

  it "holds the summaries (parent.json applied), #listed the default list, #session by id" do
    f = fixture
    snapshot = manager.snapshot(state_dir: tmpdir)

    expect(snapshot.listed.map(&:id)).to match_array(Samagotchi::Session.list(state_dir: tmpdir).map(&:id))
    expect(snapshot.sessions.map(&:id)).to include(f[:a].id, f[:c].id, f[:test].id)
    expect(snapshot.session(f[:child].id).parent_id).to eq(f[:other].id)
    expect(snapshot.fleet.children_ids(f[:other].id)).to eq([f[:child].id])
    expect(snapshot.fleet.children_ids(f[:parent].id)).to eq([])
    expect(snapshot.session("0" * 32)).to be_nil
    expect(snapshot.sessions).to be_frozen
  end

  it "is one per call: no listing kept across calls" do
    expect(manager.snapshot(state_dir: tmpdir)).not_to equal(manager.snapshot(state_dir: tmpdir))
    first = manager.snapshot(state_dir: tmpdir)
    made = link

    expect(first.session(made.id)).to be_nil
    expect(manager.snapshot(state_dir: tmpdir).session(made.id)).not_to be_nil
  end
end
