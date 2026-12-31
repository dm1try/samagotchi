# frozen_string_literal: true

require "securerandom"
require "tmpdir"
require "spec_helper"
require_relative "support/transition_holder"
require "samagotchi/schedules"
require "samagotchi/schedule_command"
require "samagotchi/session_continue"
require "samagotchi/continue_intent"
require "samagotchi/memory_usage"
require "samagotchi/session_manager"

# Durable schedules (docs/scheduling.md): the store, the lock, the recurrence
# math, the tick, the busy check and the chain prune.
RSpec.describe Samagotchi::Schedules do
  include TransitionHolder

  def session(state_dir, parent: nil, continues: nil, status: "idle", delegate: false, model: "main:m")
    now = Time.now.utc.iso8601
    Samagotchi::Session.new(
      id: SecureRandom.uuid, mode: "assist", model_name: model, working_directory: Dir.tmpdir,
      created_at: now, updated_at: now, status: status, delegate: delegate, parent_id: parent,
      continues: continues, messages: [{ role: "user", content: "the routine" }]
    ).tap { |saved| saved.save(state_dir: state_dir) }
  end

  def archived?(state_dir, id)
    Samagotchi::ArchiveStore.archived?(Samagotchi::Session.session_dir(id, state_dir: state_dir))
  end

  def every(interval)
    described_class.recurrence(every: interval)
  end

  def set_idle(state_dir, id)
    saved = Samagotchi::Session.load(id, state_dir: state_dir)
    saved.status = "idle"
    saved.save(state_dir: state_dir)
  end

  def complete_pending(state_dir, schedules, schedule_id)
    entry = schedules.lookup(schedule_id)
    return unless entry&.pending_turn_id

    finished_at = Time.iso8601(entry.firing_since) + 1
    saved = Samagotchi::Session.load(entry.pending_session_id, state_dir: state_dir)
    saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: finished_at.iso8601,
                                               enqueued_id: entry.pending_turn_id)
    saved.save(state_dir: state_dir)
    schedules.tick(now: Time.iso8601(entry.firing_since))
  end

  def store(state_dir, now: Time.now)
    described_class.new(state_dir: state_dir, clock: -> { now })
  end

  it "requires a format decision for every entry member" do
    declarations = described_class::FORMAT.members.to_h { |member| [member.name, member] }
    document_declarations = described_class::FORMAT.document_members.to_h { |member| [member.name, member] }

    expect(declarations.keys).to match_array(described_class::Entry.members)
    expect(declarations.values).to all(satisfy { |member| member.required? || member.defaulted? })
    expect(declarations.values.select(&:required?).map(&:name))
      .to match_array(%i[id anchor mode prompt recurrence next_due])
    expect(document_declarations.keys).to eq([:last_tick_at])
    expect(document_declarations.values).to all(satisfy { |member| member.defaulted? })
  end

  it "stamps the last acquired tick and warns only when the ticker is stale and auto-tick is off" do
    Dir.mktmpdir("schedules-last-tick") do |root|
      dir = File.join(root, "sessions")
      now = Time.utc(2026, 11, 10, 12)
      schedules = described_class.new(state_dir: dir, clock: -> { now })
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(false)
      allow(Samagotchi::Config).to receive(:get).with("schedule.tick_interval_minutes").and_return(5)

      expect(schedules.tick_warning(now: now)).to include("schedule.auto_tick: true", "chi schedule tick")
      schedules.tick(now: now)
      stamp = JSON.parse(File.read(schedules.path)).fetch("last_tick_at")
      expect(stamp).to eq(now.utc.iso8601)
      expect(schedules.tick_warning(now: now + 599)).to be_nil
      expect(schedules.tick_warning(now: now + 601)).to include("last 10 minutes")

      schedules.tick(dry_run: true, now: now + 601)
      expect(JSON.parse(File.read(schedules.path)).fetch("last_tick_at")).to eq(stamp)
      held = File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose
      held.flock(File::LOCK_EX)
      expect(schedules.tick(now: now + 601).locked).to be(true)
      held.flock(File::LOCK_UN)
      held.close
      expect(JSON.parse(File.read(schedules.path)).fetch("last_tick_at")).to eq(stamp)
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(true)
      expect(schedules.tick_warning(now: now + 601)).to be_nil
    ensure
      if held && !held.closed?
        held.flock(File::LOCK_UN)
        held.close
      end
    end
  end

  describe "#listing" do
    around do |example|
      Dir.mktmpdir("schedules-listing") do |root|
        @root = root
        @store = described_class.new(state_dir: File.join(root, "sessions"), clock: -> { Time.utc(2026, 11, 25, 12) })
        example.run
      end
    end

    before do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(false)
      allow(Samagotchi::Config).to receive(:get).with("schedule.tick_interval_minutes").and_return(5)
    end

    def fixture_store
      FileUtils.cp(File.expand_path("fixtures/schedules/listing_store.json", __dir__), @store.path)
    end

    it "lists every readable entry, the earliest due first, the unreadable ones' ids, and the tick warning" do
      fixture_store
      listing = @store.listing
      expect(listing.entries.map(&:id)).to eq(@store.entries(include_disabled: true).map(&:id))
      expect(listing.entries.size).to eq(10)
      expect(listing.unreadable_ids).to eq(["e1f2a3b4", nil])
      expect(listing.warning).to eq(@store.tick_warning)
      expect(listing.warning).to include("no schedule tick in the last 10 minutes")
    end

    it "reads the file and nothing else: no lock, no write, no notice claimed" do
      fixture_store
      before = [File.binread(@store.path), File.stat(@store.path).ino]
      @store.listing
      expect([File.binread(@store.path), File.stat(@store.path).ino]).to eq(before)
      expect(File.exist?(@store.lock_path)).to be(false)
      expect(JSON.parse(File.read(@store.path))["schedules"].find { |entry| entry.is_a?(Hash) && entry["disabled_notice"] })
        .not_to be_nil
    end

    it "is empty with no file, and raises Corrupt with its own words for one that isn't JSON" do
      expect(@store.listing.to_h.slice(:entries, :unreadable_ids)).to eq(entries: [], unreadable_ids: [])
      File.write(@store.path, "{not json")
      expect { @store.listing }.to raise_error(described_class::Corrupt, /schedules\.json is not readable JSON .*: fix or remove it/)
      expect(@store.entries).to eq([])
    end
  end

  it "writes every entry under the lock, so two writers in flight lose nothing" do
    Dir.mktmpdir("schedules-lock") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      schedules = store(dir)
      # Both adds are in the file at once: each reads the list, pauses, then
      # writes. Without flock both threads read the same (empty) list and the
      # second write erases the first.
      allow(schedules).to receive(:read).and_wrap_original do |original|
        sleep 0.2 # sleep-ok: the overlap the lock is meant to prevent
        original.call
      end

      threads = %w[one two].map { |prompt| Thread.new { schedules.add(target: id, prompt: prompt, recurrence: every("1h")) } }
      threads.each(&:join)

      expect(schedules.entries.map(&:prompt).sort).to eq(%w[one two])
    end
  end

  it "waits for a lock another writer holds, and the tick reports it instead of firing" do
    Dir.mktmpdir("schedules-held-lock") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: id, prompt: "Audit", recurrence: every("1m"))

      held = File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose, closed at the end
      held.flock(File::LOCK_EX)
      blocked = Thread.new { schedules.add(target: id, prompt: "later", recurrence: every("2h")) }
      sleep 0.2 # sleep-ok: the blocked thread's wait on the lock is the behaviour being tested
      expect(schedules.entries.map(&:prompt)).to eq(["Audit"])

      tick = schedules.tick(now: Time.now + 120)
      expect([tick.locked, tick.outcomes]).to eq([true, []])

      held.flock(File::LOCK_UN)
      blocked.join
      held.close

      expect(schedules.entries.map(&:prompt).sort).to eq(%w[Audit later])
      expect(schedules.lookup(entry.id).skips).to eq(0)
    end
  end

  it "disables the current schedule entry without losing a tick update made after lookup" do
    Dir.mktmpdir("schedules-change-current") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      newer_head = SecureRandom.uuid
      newer_due = (Time.now + 600).utc.iso8601
      looked_up = false
      allow(schedules).to receive(:lookup).and_wrap_original do |original, *args|
        stale = original.call(*args)
        unless looked_up
          looked_up = true
          schedules.send(:write_under_lock) do |file|
            position = file.entries.index { |candidate| candidate.is_a?(described_class::Entry) && candidate.id == entry.id }
            file.entries[position] = file.entries[position].with(skips: 4, head: newer_head, next_due: newer_due)
          end
        end
        stale
      end

      schedules.disable(entry.id)

      expect(schedules.lookup(entry.id)).to have_attributes(enabled: false, skips: 4, head: newer_head, next_due: newer_due)
    end
  end

  it "keeps schedules.json beside the sessions dir, not inside it" do
    Dir.mktmpdir("schedules-location") do |root|
      dir = File.join(root, "sessions")
      schedules = described_class.new(state_dir: dir)
      id = session(dir).id
      schedules.add(target: id, prompt: "Audit", recurrence: every("1h"))

      expect(schedules.store_dir).to eq(File.expand_path(root))
      expect(schedules.path).to eq(File.join(File.expand_path(root), described_class::FILE))
      expect(schedules.lock_path).to eq(File.join(File.expand_path(root), described_class::LOCK))
      expect(File.exist?(schedules.path)).to be(true)
      expect(File.exist?(File.join(dir, described_class::FILE))).to be(false)

      # Nothing in the sessions dir looks like a session: MemoryUsage and the
      # listing see the one session, not the schedule file.
      sessions, unreadable = Samagotchi::MemoryUsage.load_sessions(state_dir: dir)
      expect([sessions.map(&:id), unreadable]).to eq([[id], 0])
    end
  end

  it "adds a weekday schedule due at the next local occurrence" do
    Dir.mktmpdir("schedules-weekday") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      entry = store(dir).add(target: id, prompt: "Audit", recurrence: described_class.recurrence(weekday: 1, time: "09:00"),
                             title: "Monday audit")

      expect(entry.mode).to eq(described_class::CHAIN)
      expect(entry.anchor).to eq(id)
      expect(entry.head).to eq(id)
      expect(entry.keep_links).to eq(5)
      expect(entry.recurrence_words).to eq("Mon 09:00")

      today = Date.today
      date = today + ((1 - today.wday) % 7)
      wanted = Time.local(date.year, date.month, date.day, 9, 0)
      date += 7 if wanted <= Time.now
      wanted = Time.local(date.year, date.month, date.day, 9, 0)
      expect(Time.iso8601(entry.next_due)).to eq(wanted)
    end
  end

  it "refuses a prompt that is blank or bigger than 16 KiB" do
    Dir.mktmpdir("schedules-prompt") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      schedules = store(dir)
      expect { schedules.add(target: id, prompt: "   ", recurrence: every("1h")) }.to raise_error(described_class::Usage, /needs a prompt/)
      expect { schedules.add(target: id, prompt: "x" * 17_000, recurrence: every("1h")) }
        .to raise_error(described_class::Usage, /limit is 16 KiB/)
      expect(schedules.entries).to eq([])
    end
  end

  it "refuses a scratch session at add, not at the tick" do
    Dir.mktmpdir("schedules-scratch") do |root|
      dir = File.join(root, "sessions")
      scratch = Samagotchi::Session.new(id: SecureRandom.uuid, mode: "assist", model_name: "main:m", working_directory: Dir.tmpdir,
                                        created_at: Time.now.utc.iso8601, updated_at: Time.now.utc.iso8601,
                                        scratch: true, messages: [])
      scratch.save(state_dir: dir)
      expect { store(dir).add(target: scratch.id, prompt: "x", recurrence: every("1h")) }
        .to raise_error(described_class::Usage, /scratch/)
    end
  end

  it "takes one recurrence kind, and weekday needs a time" do
    expect { described_class.recurrence }.to raise_error(described_class::Usage, /needs one of/)
    expect { described_class.recurrence(every: "1h", weekday: 1, time: "09:00") }.to raise_error(described_class::Usage, /not more/)
    expect { described_class.recurrence(weekday: 1) }.to raise_error(described_class::Usage, /needs time/)
    expect { described_class.recurrence(weekday: 9, time: "09:00") }.to raise_error(described_class::Usage, /1 \(Mon\) to 7/)
    expect { described_class.recurrence(weekday: "1abc", time: "09:00") }.to raise_error(described_class::Usage, /1 \(Mon\) to 7/)
    expect { described_class.recurrence(every: "1w") }.to raise_error(described_class::Usage, /every needs an interval/)
    expect { described_class.recurrence(date: "2026-13-01") }.to raise_error(described_class::Usage, /date must be/)
  end

  it "refuses a day the month doesn't have instead of rolling into the next month" do
    expect { described_class.recurrence(date: "2026-02-30") }
      .to raise_error(described_class::Usage, "date must be a real date, got 2026-02-30")
    expect { described_class.recurrence(date: "2026-04-31T09:00") }
      .to raise_error(described_class::Usage, /date must be a real date/)
    expect { described_class.recurrence(date: "2026-02-29") }.to raise_error(described_class::Usage, /real date/)
    expect(Time.parse(described_class.recurrence(date: "2028-02-29T09:00")[:at]).getlocal.strftime("%m-%d")).to eq("02-29")
  end

  it "refuses an empty or zero interval rather than firing at every tick" do
    expect { described_class.recurrence(every: "") }.to raise_error(described_class::Usage, /needs one of every, weekday or date/)
    expect { described_class.recurrence(every: "  ") }.to raise_error(described_class::Usage, /needs one of every, weekday or date/)
    expect { described_class.recurrence(every: "0m") }.to raise_error(described_class::Usage, /every must be at least 1s, got 0m/)
    expect { described_class.recurrence(every: "0") }.to raise_error(described_class::Usage, /at least 1s/)
    expect { described_class.recurrence(every: "-5m") }.to raise_error(described_class::Usage, /every needs an interval/)

    # The guard behind the message: a zero never reaches next_due_for.
    expect(described_class.interval_seconds("0m")).to be_nil
    expect(described_class.interval_seconds("0")).to be_nil
    expect(described_class.interval_seconds("30m")).to eq(1800)

    # A field a model left empty is not a second recurrence kind.
    expect(described_class.recurrence(every: "", weekday: 1, time: "09:00")).to eq({ kind: "weekday", weekday: 1, time: "09:00" })
    expect(described_class.recurrence(every: "1h", weekday: "", time: "")).to eq({ kind: "every", interval: "1h" })
  end

  it "refuses to change a store it cannot read, rather than rewriting it" do
    Dir.mktmpdir("schedules-corrupt") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      id = session(dir).id
      schedules.add(target: id, prompt: "Audit", recurrence: every("1h"))
      File.write(schedules.path, "{\"schedules\": [") # a truncated write

      before = File.read(schedules.path)
      expect(schedules.entries).to eq([]) # listing stays lenient
      expect { schedules.add(target: id, prompt: "Another", recurrence: every("2h")) }
        .to raise_error(described_class::Corrupt, /not readable JSON/)
      expect(schedules.cancel("Audit")).to be_nil
      expect(File.read(schedules.path)).to eq(before)
    end
  end

  it "does not rewrite a corrupt store when a tick tries to stamp last_tick_at" do
    Dir.mktmpdir("schedules-corrupt-tick") do |root|
      schedules = store(File.join(root, "sessions"))
      File.write(schedules.path, "{\"schedules\": [")
      before = File.read(schedules.path)
      allow(Samagotchi::Log).to receive(:warn).and_call_original

      expect { schedules.tick(now: Time.utc(2026, 11, 10, 12)) }
        .to raise_error(described_class::Corrupt, /not readable JSON/)
      expect(Samagotchi::Log).to have_received(:warn).with(
        :worker, "store_unreadable", hash_including(error: "JSON::ParserError")
      )
      expect(File.read(schedules.path)).to eq(before)
    end
  end

  it "preserves a newer file and unknown keys through changes and ticks" do
    Dir.mktmpdir("schedules-unknown-keys") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      id = session(dir).id
      entry = schedules.add(target: id, prompt: "Audit", recurrence: every("1m"), keep_links: 0)
      allow(Samagotchi::SessionContinue).to receive(:run).and_return(double(id: id, first_turn_id: "scheduled-turn"))

      data = JSON.parse(File.read(schedules.path))
      data["version"] = 2
      data["future_field"] = { "kept" => true }
      data["schedules"].first["future_field"] = ["whatever a later chi adds"]
      seeded = { "at" => "2026-11-24T10:00:00Z", "status" => "skipped", "detail" => "busy", "session_id" => id,
                 "by" => "a later chi's field" }
      data["schedules"].first["history"] = [seeded]
      File.write(schedules.path, JSON.generate(data))

      schedules.disable(entry.id)
      schedules.enable(entry.id)
      expect(schedules.tick(now: Time.iso8601(entry.next_due) + 1).outcomes.first.status).to eq("pending")

      rewritten = JSON.parse(File.read(schedules.path))
      expect(rewritten["version"]).to eq(2)
      expect(rewritten["future_field"]).to eq("kept" => true)
      expect(rewritten["schedules"].first["future_field"]).to eq(["whatever a later chi adds"])
      expect(rewritten["schedules"].first["history"].first).to eq(seeded)
      expect(rewritten["schedules"].first["history"].map { |row| row["status"] }).to eq(%w[skipped disabled enabled])
    end
  end

  # N-1: 0.188.0 declares neither member; its StateFormat puts them in
  # `extra` and Entry#to_h writes them back, through every rewrite it makes.
  it "is read by 0.188.0's format, which keeps the members it does not know through a rewrite" do
    Dir.mktmpdir("schedules-n-minus-1") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      entry = schedules.add(target: session(dir).id, prompt: "Audit", recurrence: every("1m"))
      added = %i[disabled_notice history]
      notice = { "kind" => "skipped", "count" => 12, "reason" => "busy", "at" => "2026-11-24T10:00:00Z" }
      history = [{ "at" => "2026-11-24T10:00:00Z", "status" => "skipped", "detail" => "busy", "session_id" => nil }]
      data = JSON.parse(File.read(schedules.path))
      data["schedules"].first["disabled_notice"] = notice
      data["schedules"].first["history"] = history
      File.write(schedules.path, JSON.generate(data))

      older = Samagotchi::StateFormat.new(
        version: described_class::VERSION,
        members: described_class::FORMAT.members.reject { |member| added.include?(member.name) },
        document_members: described_class::FORMAT.document_members
      )
      read = older.read(JSON.parse(File.read(schedules.path)), collection: "schedules")
      record = read.entries.first
      expect(record).to be_readable
      expect(record.extra).to include("disabled_notice" => notice, "history" => history)

      changed = record.with(attributes: record.attributes.merge(enabled: false))
      body = older.write(read.with(entries: [changed]), collection: "schedules", updated_at: nil)
      File.write(schedules.path, JSON.generate(body))
      expect(schedules.lookup(entry.id)).to have_attributes(enabled: false, disabled_notice: notice.transform_keys(&:to_sym),
                                                            history: history.map { |row| row.transform_keys(&:to_sym) })
    end
  end

  it "defaults declared fields and keeps entries missing required fields through writes" do
    Dir.mktmpdir("schedules-missing-fields") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      id = session(dir).id
      legacy = schedules.add(target: id, prompt: "Legacy", recurrence: every("1h"))
      current = schedules.add(target: id, prompt: "Current", recurrence: every("2h"))

      data = JSON.parse(File.read(schedules.path))
      legacy_data, unreadable_data = data["schedules"]
      legacy_data.delete("head")
      legacy_data.delete("skips")
      unreadable_data.delete("prompt")
      File.write(schedules.path, JSON.generate(data))

      warnings = []
      allow(Samagotchi::Log).to receive(:warn) { |*args| warnings << args }
      entries = schedules.entries
      expect(warnings.length).to eq(1)
      expect(warnings.first[0..1]).to eq([:worker, "schedule_entry_unreadable"])
      expect(warnings.first.last).to include(id: current.id, missing: ["prompt"])
      expect(entries.map(&:id)).to eq([legacy.id])
      expect([entries.first.head, entries.first.skips]).to eq([id, 0])

      warnings.clear
      schedules.disable(legacy.id)
      expect(warnings.length).to eq(2)
      rewritten = JSON.parse(File.read(schedules.path))
      expect(rewritten["schedules"].last).to eq(unreadable_data)
    end
  end

  it "adds nothing when the interval is zero" do
    Dir.mktmpdir("schedules-zero") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      schedules = store(dir)
      expect { schedules.add(target: id, prompt: "Audit", recurrence: described_class.recurrence(every: "0m")) }
        .to raise_error(described_class::Usage, /at least 1s/)
      expect(schedules.entries).to eq([])
    end
  end

  it "keeps a weekday schedule on its wall clock across a DST change" do
    Dir.mktmpdir("schedules-dst") do |root|
      dir = File.join(root, "sessions")
      previous_zone = ENV["TZ"]
      ENV["TZ"] = "America/New_York"
      begin
        id = session(dir).id
        schedules = store(dir, now: Time.local(2026, 3, 5, 12, 0)) # Thursday before the fold
        entry = schedules.add(target: id, prompt: "Weekly", recurrence: described_class.recurrence(weekday: 1, time: "09:00"))
        due = Time.iso8601(entry.next_due)
        expect(due.localtime.strftime("%a %H:%M")).to eq("Mon 09:00")
        expect(due.localtime.to_date).to eq(Date.new(2026, 3, 9))

        # 02:30 on the spring-forward day does not exist: it fires at the
        # next valid minute.
        gap = described_class.local_moment(2026, 3, 8, 2, 30)
        expect(gap.localtime.strftime("%H:%M")).to eq("03:00")
      ensure
        ENV["TZ"] = previous_zone
      end
    end
  end

  it "matches Sunday with weekday 7: today when the time is still ahead, next week when it is past" do
    Dir.mktmpdir("schedules-sunday") do |root|
      dir = File.join(root, "sessions")
      id = session(dir).id
      # 2026-11-08 is a Sunday.
      schedules = store(dir, now: Time.local(2026, 11, 8, 12, 0))

      later = schedules.add(target: id, prompt: "Sunday later", recurrence: described_class.recurrence(weekday: 7, time: "18:00"))
      expect(Time.iso8601(later.next_due)).to eq(Time.local(2026, 11, 8, 18, 0))

      earlier = schedules.add(target: id, prompt: "Sunday earlier", recurrence: described_class.recurrence(weekday: 7, time: "09:00"))
      expect(Time.iso8601(earlier.next_due)).to eq(Time.local(2026, 11, 15, 9, 0))
      expect(earlier.recurrence_words).to eq("Sun 09:00")
    end
  end

  it "keeps a Sunday schedule on its wall clock across a DST change" do
    Dir.mktmpdir("schedules-sunday-dst") do |root|
      dir = File.join(root, "sessions")
      previous_zone = ENV["TZ"]
      ENV["TZ"] = "America/New_York"
      begin
        id = session(dir).id
        schedules = store(dir, now: Time.local(2026, 3, 5, 12, 0)) # Thursday before the fold
        entry = schedules.add(target: id, prompt: "Sunday", recurrence: described_class.recurrence(weekday: 7, time: "09:00"))
        due = Time.iso8601(entry.next_due)
        expect(due.localtime.strftime("%a %H:%M")).to eq("Sun 09:00")
        expect(due.localtime.to_date).to eq(Date.new(2026, 3, 8))
      ensure
        ENV["TZ"] = previous_zone
      end
    end
  end

  it "refuses an ambiguous prefix or title, naming the schedules that match" do
    Dir.mktmpdir("schedules-ambiguous") do |root|
      dir = File.join(root, "sessions")
      # Only the schedule ids are fixed (AtomicFile's temp names also use hex).
      fixed = %w[a1b2c3d4e5f6a7b8 a1b2c3d4e5f6a7c9]
      allow(SecureRandom).to receive(:hex).and_wrap_original do |original, length|
        length == 8 ? fixed.shift : original.call(length)
      end
      id = session(dir).id
      schedules = store(dir)
      first = schedules.add(target: id, prompt: "One", recurrence: every("1h"), title: "Audit")
      schedules.disable(first.id) # a disabled entry is not a duplicate, but it still answers a lookup
      schedules.add(target: id, prompt: "Two", recurrence: every("2h"), title: "Audit")

      expect(schedules.lookup("a1b2c3d4e5f6a7b8").prompt).to eq("One")
      expect(schedules.lookup("a1b2c3d4e5f6a7b").id).to eq(first.id)

      expect { schedules.lookup("a1b2c3") }.to raise_error(described_class::Usage,
                                                           /a1b2c3 matches 2 schedules: a1b2c3d4e5f6a7b8, a1b2c3d4e5f6a7c9/)
      expect { schedules.cancel("a1b2c3") }.to raise_error(described_class::Usage, /matches 2 schedules/)
      expect { schedules.disable("Audit") }.to raise_error(described_class::Usage, /Audit matches 2 schedules/)
      expect(schedules.entries(include_disabled: true).size).to eq(2)

      # A full id still resolves.
      expect(schedules.enable("a1b2c3d4e5f6a7c9").id).to eq("a1b2c3d4e5f6a7c9")
    end
  end

  it "takes an unreadable entry's exact id over a readable schedule whose id starts with it" do
    Dir.mktmpdir("schedules-exact-unreadable") do |root|
      dir = File.join(root, "sessions")
      allow(SecureRandom).to receive(:hex).and_wrap_original do |original, length|
        length == 8 ? "a6deadbeef000000" : original.call(length)
      end
      schedules = store(dir)
      healthy = schedules.add(target: session(dir).id, prompt: "Audit", recurrence: every("1h"))
      data = JSON.parse(File.read(schedules.path))
      data["schedules"] << { "id" => "a6", "anchor" => healthy.anchor }
      File.write(schedules.path, JSON.generate(data))

      # Show, edit, enable and disable don't reach an entry that doesn't read,
      # and don't take the other schedule either.
      expect(schedules.lookup("a6")).to be_nil
      expect([schedules.disable("a6"), schedules.edit("a6", title: "X")]).to eq([nil, nil])
      expect(schedules.lookup("a6d").id).to eq(healthy.id)

      expect(schedules.cancel("a6")).to have_attributes(id: "a6")
      expect(schedules.entries.map(&:id)).to eq([healthy.id])
      expect(schedules.listing.unreadable_ids).to eq([])
    end
  end

  it "fires a chain entry once, archiving the previous link and moving the head" do
    Dir.mktmpdir("schedules-chain") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit the queue", recurrence: every("1m"))

      fired = schedules.tick(now: Time.now + 60).outcomes.first
      expect(fired.status).to eq("pending")
      expect(fired.detail).to start_with("new link")

      stored = schedules.lookup(entry.id)
      expect(stored.head).to eq(fired.entry.head)
      expect(archived?(dir, anchor)).to be(true)
      expect(Samagotchi::Session.load(stored.head, state_dir: dir).continues).to eq(anchor)
      # The link's first turn is the schedule's (its origin, ClientId.schedule).
      expect(Samagotchi::Session.load(stored.head, state_dir: dir).first_turn_client_id).to eq("system:schedule:#{entry.id}")
      expect(stored.failures).to eq(0)
      expect(stored.skips).to eq(0)
      expect(Time.iso8601(stored.next_due)).to be > Time.now
    end
  end

  it "leaves a chain link's fallback to the default model as a line in its conversation" do
    Dir.mktmpdir("schedules-chain-fallback") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      stub_hosts_config("main" => { "host" => "localhost", "port" => 8080 })
      schedules = store(dir)
      schedules.add(target: session(dir, model: "gone:org/model").id, prompt: "Audit the queue", recurrence: every("1m"))

      fired = schedules.tick(now: Time.now + 60).outcomes.first

      expect(fired.status).to eq("pending")
      expect(Samagotchi::Bridge::CardStore.saved(Samagotchi::Session.session_dir(fired.entry.head, state_dir: dir)))
        .to match([include(hook: "model", level: "warn", text: match(%r{\Agone:org/model can't run .*; started on spec-model\z}))])
    end
  end

  # An entry stored before the add refused a ! prompt: its firing would be
  # refused at the link's intake, so it fails here instead, starting no link
  # and archiving nothing, and counts toward max_failures.
  it "fails a stored chain entry whose prompt is a shell line, starting no link" do
    Dir.mktmpdir("schedules-chain-shell") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "touch x", recurrence: every("1m"))
      file = File.join(root, "schedules.json")
      File.write(file, File.read(file).sub('"prompt": "touch x"', '"prompt": "!touch x"'))
      expect(schedules.lookup(entry.id).prompt).to eq("!touch x")

      fired = schedules.tick(now: Time.now + 60).outcomes.first

      expect(fired).to have_attributes(status: "failed", detail: Samagotchi::CommandIntake::REFUSED)
      expect(Samagotchi::Session.list(state_dir: dir).map(&:id)).to eq([anchor])
      expect(archived?(dir, anchor)).to be(false)
      expect(schedules.lookup(entry.id).failures).to eq(1)
    end
  end

  # Its Bridge would refuse it, but a delivery that falls back to the input
  # file is accepted: it fails before any delivery instead.
  it "fails a stored same-mode entry whose prompt is a shell line, delivering nothing" do
    Dir.mktmpdir("schedules-same-shell") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "touch x", recurrence: every("1m"), mode: "same")
      file = File.join(root, "schedules.json")
      File.write(file, File.read(file).sub('"prompt": "touch x"', '"prompt": "!touch x"'))
      allow(Samagotchi::SessionManager).to receive(:deliver_turn)

      fired = schedules.tick(now: Time.now + 60).outcomes.first

      expect(fired).to have_attributes(status: "failed", detail: Samagotchi::CommandIntake::REFUSED)
      expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, head: anchor)
    end
  end

  it "fires one entry per chain per tick, and retries the other at the next one" do
    Dir.mktmpdir("schedules-chain-once") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      first = schedules.add(target: anchor, prompt: "Audit", title: "Audit", recurrence: every("5m"))
      second = schedules.add(target: anchor, prompt: "Check the build", title: "Check", recurrence: every("5m"))
      due = first.next_due # both were added at the same clock, so both are due now

      tick = schedules.tick(now: Time.now + 300)
      expect(tick.outcomes.map(&:status).sort).to eq(%w[pending skipped])
      fired = tick.outcomes.find { |outcome| outcome.status == "pending" }
      held = tick.outcomes.find { |outcome| outcome.status == "skipped" }
      expect(held.id).to eq([first.id, second.id].reject { |id| id == fired.id }.first)
      expect(held.detail).to eq("the chain just fired; retry at the next tick")

      # The link the first firing made is still standing: the second entry did
      # not continue it and archive it before its prompt ever ran.
      link = schedules.lookup(fired.id).head
      expect(archived?(dir, link)).to be(false)
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(2)

      # The skip is not a lost occurrence: the clock stayed at the moment the
      # tick tried.
      held_entry = schedules.lookup(held.id)
      expect([held_entry.skips, held_entry.failures, held_entry.next_due, held_entry.head, held_entry.enabled])
        .to eq([1, 0, due, anchor, true])

      # Another tick cannot continue the new link while its schedule turn is
      # still in flight, even if the worker has gone idle.
      set_idle(dir, link)
      again = schedules.tick(now: Time.now + 420)
      expect(again.outcomes.map(&:status)).to eq(%w[pending skipped])
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(2)
      expect(again.outcomes.find { |outcome| outcome.status == "skipped" }.detail)
        .to eq("a schedule turn is still pending in this chain")
    end
  end

  # The tick's dominant cost is the chain walk: every entry's target, its
  # chain key and its busy check resolve over one SessionChain::Links.
  it "lists the sessions once for a whole tick's checks" do
    Dir.mktmpdir("schedules-one-listing") do |root|
      dir = File.join(root, "sessions")
      first = session(dir)
      Samagotchi::ArchiveStore.archive(first.id, state_dir: dir)
      head = session(dir, continues: first.id).id
      other = session(dir).id
      schedules = store(dir)
      schedules.add(target: first.id, prompt: "Audit", recurrence: every("1m"))
      schedules.add(target: head, prompt: "Check", recurrence: every("1m"), mode: "same")
      schedules.add(target: other, prompt: "Sweep", recurrence: every("1m"))

      expect(Samagotchi::Session).to receive(:list).once.and_call_original
      tick = schedules.tick(dry_run: true, now: Time.now + 60)

      expect(tick.outcomes.map(&:status)).to eq(%w[dry dry dry])
    end
  end

  it "takes the earliest due entry first, so a chain's entries take turns" do
    Dir.mktmpdir("schedules-fair") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      # Added in this order, due at the same moment: file order would fire the
      # first one every tick and starve the other two into max_skips.
      a = schedules.add(target: anchor, prompt: "A", title: "A", recurrence: every("1m"))
      b = schedules.add(target: anchor, prompt: "B", title: "B", recurrence: every("1m"))
      c = schedules.add(target: anchor, prompt: "C", title: "C", recurrence: every("1m"))
      now = Time.now + 60

      fired = []
      3.times do |round|
        tick = schedules.tick(now: now + (round * 60))
        turns = tick.outcomes.select { |outcome| outcome.status == "pending" }
        fired.concat(turns.map(&:title))
        tick.outcomes.each do |outcome|
          set_idle(dir, schedules.lookup(outcome.id).head) if outcome.status == "pending"
        end
        turns.each { |outcome| complete_pending(dir, schedules, outcome.id) }
      end

      expect(fired.uniq.sort).to eq(%w[A B C])
      [a, b, c].each do |added|
        entry = schedules.lookup(added.id)
        expect(entry.enabled).to be(true)
        expect(entry.skips).to be < entry.max_skips
      end
      # One line: the three firings continue each other, not three separate
      # chains hanging off the anchor.
      chain = []
      id = Samagotchi::SessionChain.latest(anchor, state_dir: dir)
      while id
        chain << id
        id = Samagotchi::Session.load(id, state_dir: dir).continues
      end
      expect(chain.size).to eq(4)
      expect(chain).to include(*schedules.entries.map(&:head))
    end
  end

  it "changes nothing on --dry-run" do
    Dir.mktmpdir("schedules-dry") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      before = schedules.lookup(entry.id)

      tick = schedules.tick(dry_run: true, now: Time.now + 60)
      expect(tick.outcomes.map(&:status)).to eq(["dry"])
      expect(schedules.lookup(entry.id)).to eq(before)
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(1)
    end
  end

  # C1: a chain firing that finds the head's last link still starting (a
  # firing of another ticker just continued it) waits for the next tick.
  it "skips a chain firing whose last link's worker is still starting" do
    Dir.mktmpdir("schedules-starting") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      Samagotchi::StartingMarker.mark(anchor, state_dir: dir)

      tick = schedules.tick(now: Time.now + 120)

      expect(tick.outcomes.map(&:status)).to eq(["skipped"])
      expect(tick.outcomes.first.detail).to eq("its worker is starting or leaving")
      # Between the busy check and the firing, the archive refuses it the same way.
      expect(Samagotchi::Schedules::SKIP_REASONS).to include("starting", "starting_child")
    end
  end

  it "skips a session being deleted before a stop marker in both schedule modes" do
    [described_class::CHAIN, described_class::SAME].product([false, true]).each do |mode, stopped|
      Dir.mktmpdir("schedules-deleting") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode)
        Samagotchi::Session.mark_stopped(anchor, state_dir: dir) if stopped
        owner = Samagotchi::OwnerLock::Owner.new(pid: Process.pid, kind: Samagotchi::OwnerLock::DELETING)
        allow(Samagotchi::OwnerLock).to receive(:settled).and_return(owner)

        outcome = schedules.tick(now: Time.now + 120).outcomes.first

        expect(outcome).to have_attributes(status: "skipped", detail: "the session is being deleted")
      end
    end
  end

  it "has skip words for every busy cell the lifecycle table holds for schedules" do
    cells = %i[sched_chain sched_same].flat_map { |op| Samagotchi::SessionLifecycle::ALLOWED.fetch(op).values }.uniq

    expect(cells - %i[go worker_newer]).to all(satisfy { |cell| described_class::BUSY_WORDS.key?(cell) })
  end

  it "skips a target being deleted whose JSON is gone already, in both schedule modes" do
    [described_class::CHAIN, described_class::SAME].each do |mode|
      Dir.mktmpdir("schedules-deleting-gone") do |root|
        dir = File.join(root, "sessions")
        target = session(dir).id
        schedules = store(dir)
        # The tick resolved the target (its listing) before the delete took the JSON.
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        links.session(target)
        File.delete(File.join(dir, "#{target}.json"))
        owner = Samagotchi::OwnerLock::Owner.new(pid: Process.pid, kind: Samagotchi::OwnerLock::DELETING)
        allow(Samagotchi::OwnerLock).to receive(:settled).and_return(owner)

        verdict = schedules.send(:busy_reason, double("schedule entry", mode: mode), links, target)

        expect(verdict).to eq([:skip, "the session is being deleted", "deleting"])
      end
    end
  end

  it "waits a storage migration out and fires, or skips it as a migration while one holds" do
    [described_class::CHAIN, described_class::SAME].each do |mode|
      Dir.mktmpdir("schedules-migrating") do |root|
        dir = File.join(root, "sessions")
        target = session(dir).id
        schedules = store(dir)
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        owner = Samagotchi::OwnerLock.acquire(File.join(dir, target), kind: Samagotchi::OwnerLock::MIGRATING)
        stub_const("Samagotchi::OwnerLock::MIGRATING_WAIT", 0.1)

        # Still held past the wait: skipped as a migration, never as a
        # starting worker's.
        verdict = schedules.send(:busy_reason, double("schedule entry", mode: mode), links, target)
        expect(verdict).to eq([:skip, "the session is being migrated; try again in a moment", "migrating"])

        # Waited out: the session is read as it is after the conversion — free.
        owner.release
        expect(schedules.send(:busy_reason, double("schedule entry", mode: mode), links, target)).to be_nil
      end
    end
  end

  # Audit r25's edge: a session a one-turn chi --non-interactive run (or an
  # older chi's terminal) holds — the owner lock's kind tui, unmarked — is
  # not free: every firing skips with the run's words and a code beside
  # them, counting as a skip like every other busy skip, never as a failure
  # toward max_failures (the fire path's refusal used to fail it three times
  # and turn the schedule off).
  it "skips a firing at a session a one-turn run holds, in both modes" do
    [described_class::CHAIN, described_class::SAME].each do |mode|
      Dir.mktmpdir("schedules-tui-owned") do |root|
        dir = File.join(root, "sessions")
        allow(Process).to receive(:spawn).and_return(12_345)
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode)
        lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(anchor, state_dir: dir), kind: "tui")

        3.times do
          expect(schedules.tick(now: Time.now + 120).outcomes.first)
            .to have_attributes(status: "skipped", detail: described_class::BusyPart::TUI_WORDS,
                                code: described_class::BusyPart::TUI_CODE)
        end
        stored = schedules.lookup(entry.id)
        expect([stored.failures, stored.skips, stored.enabled]).to eq([0, 3, true])
        expect(stored.history.last).to include(status: "skipped", detail: described_class::BusyPart::TUI_WORDS,
                                               code: described_class::BusyPart::TUI_CODE)
        lock.release
      end
    end
  end

  it "skips a worker on a newer chi in both schedule modes" do
    [described_class::CHAIN, described_class::SAME].each do |mode|
      Dir.mktmpdir("schedules-newer") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode)
        owner = Samagotchi::OwnerLock::Owner.new(pid: 4242, kind: "worker", started_at: Time.now.iso8601(3))
        allow(Samagotchi::OwnerLock).to receive(:settled).and_return(owner)
        Samagotchi::WorkerSidecar.new(
          port: 45_678, pid: 4242, features: %w[restart activity], version: Samagotchi::VERSION, epoch: "spec",
          started_at: "2020-01-01T00:00:00Z", protocol: Samagotchi::WorkerLink::PROTOCOL + 1
        ).write(Samagotchi::Session.session_dir(anchor, state_dir: dir))

        outcome = schedules.tick(now: Time.now + 120).outcomes.first

        expect(outcome).to have_attributes(
          status: "skipped", detail: "its worker runs a newer chi: restart chi web or update this chi"
        )
      end
    end
  end

  it "leaves next_due alone when the target is busy, and disables after max_skips" do
    Dir.mktmpdir("schedules-skip") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      due = entry.next_due
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(anchor, state_dir: dir), prompt: "wait for me")

      3.times do
        tick = schedules.tick(now: Time.now + 120)
        expect(tick.outcomes.first.status).to eq("skipped")
      end
      expect(schedules.lookup(entry.id).skips).to eq(3)
      expect(schedules.lookup(entry.id).next_due).to eq(due)

      9.times { schedules.tick(now: Time.now + 120) }
      disabled = schedules.lookup(entry.id)
      expect(disabled.enabled).to be(false)
      expect(disabled.last_result).to start_with("disabled:")
      expect(schedules.entries).to eq([])
      expect(schedules.entries(include_disabled: true).size).to eq(1)
    end
  end

  it "resets skips and failures when a firing succeeds" do
    Dir.mktmpdir("schedules-reset") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 3)
      inbox = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      Samagotchi::SessionInbox.write_input(inbox, prompt: "queued")
      schedules.tick(now: Time.now + 120)
      schedules.tick(now: Time.now + 120)
      expect(schedules.lookup(entry.id).skips).to eq(2)
      Samagotchi::SessionInbox.find_new_input_files(inbox).each { |file| File.delete(file) }
      schedules.tick(now: Time.now + 120)
      complete_pending(dir, schedules, entry.id)
      after = schedules.lookup(entry.id)
      expect([after.skips, after.failures, after.enabled]).to eq([0, 0, true])
    end
  end

  it "moves to the next occurrence with catch_up none when a whole cycle has passed" do
    Dir.mktmpdir("schedules-catchup") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1h"), catch_up: "none")
      ticked = Time.now + 7800
      tick = schedules.tick(now: ticked)
      expect(tick.outcomes.first.status).to eq("missed")
      after = schedules.lookup(entry.id)
      expect(after.last_result).to eq("missed")
      expect(Time.iso8601(after.next_due)).to be > ticked
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(1)
    end
  end

  it "fires a catch_up none entry that is only a tick late" do
    Dir.mktmpdir("schedules-catchup-late-tick") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      monday = Time.local(2026, 11, 2, 8, 50) # 2026-11-02 is a Monday
      anchor = session(dir).id
      schedules = store(dir, now: monday)
      entry = schedules.add(target: anchor, prompt: "Audit", catch_up: "none",
                            recurrence: described_class.recurrence(weekday: 1, time: "09:00"))
      expect(Time.iso8601(entry.next_due)).to eq(Time.local(2026, 11, 2, 9, 0))

      # 20 minutes late: the next Monday is still ahead, so this is a late tick,
      # not a missed cycle, and the schedule runs.
      tick = schedules.tick(now: Time.local(2026, 11, 2, 9, 20))
      expect(tick.outcomes.first.status).to eq("pending")
      after = schedules.lookup(entry.id)
      expect(after.last_result).to start_with("new link")
      expect(Time.iso8601(after.next_due)).to eq(Time.local(2026, 11, 9, 9, 0))
    end
  end

  it "misses a catch_up none weekday schedule a whole cycle late and moves it to the next one" do
    Dir.mktmpdir("schedules-catchup-cycle") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir, now: Time.local(2026, 11, 2, 8, 50))
      entry = schedules.add(target: anchor, prompt: "Audit", catch_up: "none",
                            recurrence: described_class.recurrence(weekday: 1, time: "09:00"))

      # The machine was asleep all week: the tick finds Monday's occurrence and
      # the one after it already past.
      tick = schedules.tick(now: Time.local(2026, 11, 9, 9, 30))
      expect(tick.outcomes.first.status).to eq("missed")
      after = schedules.lookup(entry.id)
      expect([after.last_result, Time.iso8601(after.next_due)])
        .to eq(["missed", Time.local(2026, 11, 16, 9, 0)])
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(1)
    end
  end

  it "fires a `date` one-off late with catch_up none: there is no next occurrence to compare" do
    Dir.mktmpdir("schedules-catchup-date") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      at = Time.local(2026, 11, 20, 9, 0)
      anchor = session(dir).id
      schedules = store(dir, now: at + 3600)
      entry = schedules.add(target: anchor, prompt: "One thing", catch_up: "none",
                            recurrence: described_class.recurrence(date: "2026-11-20T09:00"))

      outcome = schedules.tick(now: at + 3600).outcomes.first
      expect(outcome.status).to eq("pending")
      after = schedules.lookup(entry.id)
      expect([after.enabled, after.next_due, after.last_result]).to eq([false, nil, "new link #{after.head[0, 8]}"])
    end
  end

  it "counts a skip, not a failure, when a delegate child is running" do
    Dir.mktmpdir("schedules-child") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      child = session(dir, parent: anchor, delegate: true, status: Samagotchi::Session::STATUS_RUNNING)
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(child.id, state_dir: dir), kind: "tui")

      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect(outcome.status).to eq("skipped")
      expect(outcome.detail).to include(child.id[0, 8])
      after = schedules.lookup(entry.id)
      expect([after.failures, after.skips]).to eq([0, 1])
      lock.release
    end
  end

  it "fails and disables after max_failures against a gone session" do
    Dir.mktmpdir("schedules-failures") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 3)
      FileUtils.rm_f(Samagotchi::Session.session_file(anchor, state_dir: dir))
      FileUtils.rm_rf(Samagotchi::Session.session_dir(anchor, state_dir: dir))

      3.times do
        tick = schedules.tick(now: Time.now + 120)
        expect(tick.outcomes.first.status).to eq("failed")
      end
      after = schedules.lookup(entry.id)
      expect([after.failures, after.enabled]).to eq([3, false])
      expect(schedules.entries).to eq([])
    end
  end

  describe "an outcome that disables its schedule (Outcome#disabled, docs/scheduling.md)" do
    def gone(dir, id)
      FileUtils.rm_f(Samagotchi::Session.session_file(id, state_dir: dir))
      FileUtils.rm_rf(Samagotchi::Session.session_dir(id, state_dir: dir))
    end

    it "keeps an owner's disable through an in-flight skip and pending failure" do
      Dir.mktmpdir("schedules-owner-disabled-outcome") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        skipped_entry = schedules.add(target: anchor, prompt: "Skip", recurrence: every("1m"))
        firing = schedules.send(:advance, skipped_entry, Time.now)
        schedules.send(:write_under_lock) { |file| file.entries[0] = firing }
        schedules.disable(skipped_entry.id)
        schedules.send(:record, firing, described_class::Outcome.new(id: firing.id, status: "skipped", detail: "busy"))
        expect(schedules.lookup(skipped_entry.id)).to have_attributes(enabled: false, skips: 1)

        failed_entry = schedules.add(target: anchor, prompt: "Fail", recurrence: every("1m"), mode: described_class::SAME)
        pending = schedules.send(:advance, failed_entry, Time.now)
                       .with(pending_session_id: anchor, pending_turn_id: "turn")
        schedules.send(:write_under_lock) do |file|
          position = file.entries.index { |candidate| candidate.is_a?(described_class::Entry) && candidate.id == failed_entry.id }
          file.entries[position] = pending
        end
        schedules.disable(failed_entry.id)

        updated = schedules.send(:finish_pending, schedules.lookup(failed_entry.id),
                                 described_class::Outcome.new(id: pending.id, status: "failed", detail: "turn failed"))
        expect(updated).to have_attributes(enabled: false, failures: 1)
      end
    end

    it "re-enables a date one-off when a skip puts its advanced moment back" do
      Dir.mktmpdir("schedules-date-skip") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Once", recurrence: described_class.recurrence(date: "2026-11-20T09:00"))

        advanced = schedules.send(:advance, entry, Time.local(2026, 11, 20, 9))
        skipped = schedules.send(:skipped, advanced, "busy")

        expect([advanced.enabled, skipped.enabled, skipped.skips]).to eq([false, true, 1])
      end
    end

    # A message waits, and another start is on its way: the tick makes none.
    def busy(dir, id)
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_return(:starting)
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(id, state_dir: dir), prompt: "wait for me")
    end

    it "says so on the skip that reaches max_skips, carrying the entry as stored; the skips before it don't" do
      Dir.mktmpdir("schedules-disabled-skip") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 2)
        busy(dir, anchor)

        first = schedules.tick(now: Time.now + 120).outcomes.first
        expect(first).to have_attributes(status: "skipped", disabled: false)
        last = schedules.tick(now: Time.now + 120).outcomes.first
        expect(last).to have_attributes(status: "skipped", disabled: true)
        expect(last.entry).to have_attributes(id: entry.id, skips: 2, enabled: false)
        expect(last.session_id).to eq(anchor)
        expect(schedules.lookup(entry.id).enabled).to be(false)
      end
    end

    it "says so on the failure that reaches max_failures" do
      Dir.mktmpdir("schedules-disabled-fail") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 2)
        gone(dir, anchor)

        expect(schedules.tick(now: Time.now + 120).outcomes.first.disabled).to be(false)
        last = schedules.tick(now: Time.now + 120).outcomes.first
        expect(last).to have_attributes(status: "failed", disabled: true)
        expect(last.entry).to have_attributes(failures: 2, enabled: false)
      end
    end

    it "says so when a pending turn's failure reaches max_failures" do
      Dir.mktmpdir("schedules-disabled-pending") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1d"), mode: "same", max_failures: 1)
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "turn" })
        )
        started_at = Time.iso8601(entry.next_due) + 1
        expect(schedules.tick(now: started_at).outcomes.first).to have_attributes(status: "pending", disabled: false)
        saved = Samagotchi::Session.load(anchor, state_dir: dir)
        saved.last_turn = Samagotchi::LastTurn.new(outcome: "failed", ended_at: (started_at + 1).iso8601, enqueued_id: "turn")
        saved.save(state_dir: dir)

        resolved = schedules.tick(now: started_at + 2).outcomes.first
        expect(resolved).to have_attributes(status: "failed", disabled: true)
        expect(resolved.entry).to have_attributes(failures: 1, enabled: false)
      end
    end

    it "doesn't say that a turn nobody confirmed was not accepted: it may have arrived" do
      Dir.mktmpdir("schedules-unconfirmed") do |root|
        dir = File.join(root, "sessions")
        schedules = store(dir)
        entry = schedules.add(target: session(dir).id, prompt: "Check", recurrence: every("1d"), mode: "same")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :timeout, ack: Samagotchi::SessionManager::Arrival.unknown_ack)
        )

        expect(schedules.tick(now: Time.iso8601(entry.next_due) + 1).outcomes.first)
          .to have_attributes(status: "failed", detail: Samagotchi::SessionManager::Arrival.unknown_words)
      end
    end

    it "never on a --dry-run at the budget, nor on a `date` one-off that fails" do
      Dir.mktmpdir("schedules-disabled-not") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 1)
        busy(dir, anchor)
        expect(schedules.tick(dry_run: true, now: Time.now + 120).outcomes.first.disabled).to be(false)
        expect(schedules.lookup(entry.id).enabled).to be(true)

        other = session(dir).id
        one_off = schedules.add(target: other, prompt: "Once", recurrence: described_class.recurrence(date: "2026-11-20T09:00"),
                                max_failures: 1)
        gone(dir, other)
        outcome = schedules.tick(now: Time.now + 120).outcomes.find { |candidate| candidate.id == one_off.id }
        expect(outcome).to have_attributes(status: "failed", disabled: false)
      end
    end

    it "says so on a run-now that uses up the budget" do
      Dir.mktmpdir("schedules-disabled-run-now") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1h"), max_skips: 1)
        busy(dir, anchor)

        expect(schedules.run_now(entry.id)).to have_attributes(status: "skipped", disabled: true)
      end
    end

    it "is not an owner's disable made between the pass's start and its end" do
      Dir.mktmpdir("schedules-disabled-owner") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
        busy(dir, anchor)
        allow(schedules).to receive(:read).and_wrap_original do |original, **kw|
          file = original.call(**kw)
          next file if kw[:strict]

          file.with(entries: file.entries.map { |stored| stored.is_a?(described_class::Entry) ? stored.with(enabled: false) : stored })
        end

        expect(schedules.tick(now: Time.now + 120).outcomes.first).to have_attributes(status: "skipped", disabled: false)
      end
    end

    it "does not mark a skip disabled when failures, but not skips, reached their budget" do
      Dir.mktmpdir("schedules-disabled-other-budget") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 2, max_failures: 1)
        busy(dir, anchor)
        allow(schedules).to receive(:read).and_wrap_original do |original, **kw|
          file = original.call(**kw)
          next file if kw[:strict]

          file.with(entries: file.entries.map do |stored|
            stored.is_a?(described_class::Entry) ? stored.with(enabled: false, failures: stored.max_failures) : stored
          end)
        end

        expect(schedules.tick(now: Time.now + 120).outcomes.first).to have_attributes(status: "skipped", disabled: false)
      end
    end
  end

  describe "the disabled notice any ticker leaves (#claim_disabled_notices, docs/scheduling.md)" do
    def gone(dir, id)
      FileUtils.rm_f(Samagotchi::Session.session_file(id, state_dir: dir))
      FileUtils.rm_rf(Samagotchi::Session.session_dir(id, state_dir: dir))
    end

    # A message waits, and another start is on its way: the tick makes none.
    def busy(dir, id)
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_return(:starting)
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(id, state_dir: dir), prompt: "wait for me")
    end

    def stored_notice(schedules, id)
      JSON.parse(File.read(schedules.path)).fetch("schedules").find { |raw| raw["id"] == id }["disabled_notice"]
    end

    it "is left by a cron-style tick that used up the budget, claimed once with the push's payload" do
      Dir.mktmpdir("schedules-notice-cron") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), title: "Heartbeat", max_skips: 2)
        busy(dir, anchor)
        first_at = Time.now + 120
        schedules.tick(now: first_at)
        expect(schedules.lookup(entry.id).disabled_notice).to be_nil

        last_at = Time.now + 240
        schedules.tick(now: last_at)
        expect(stored_notice(schedules, entry.id)).to eq(
          "kind" => "skipped", "count" => 2, "reason" => "a prompt is queued for it", "at" => last_at.utc.iso8601
        )

        expect(schedules.claim_disabled_notices(now: last_at)).to eq([
          { id: entry.id, title: "Heartbeat", kind: "skipped", count: 2, reason: "a prompt is queued for it",
            session_id: anchor, at: last_at.utc.iso8601 }
        ])
        expect(stored_notice(schedules, entry.id)).to be_nil
        expect(schedules.claim_disabled_notices(now: last_at)).to eq([])
      end
    end

    it "is left by a failure at the budget and by a run-now that used it up" do
      Dir.mktmpdir("schedules-notice-fail") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        other = session(dir).id
        schedules = store(dir)
        failing = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 1)
        run_now = schedules.add(target: other, prompt: "Check", recurrence: every("1h"), max_skips: 1)
        gone(dir, anchor)
        busy(dir, other)

        schedules.tick(now: Time.now + 120)
        expect(schedules.run_now(run_now.id)).to have_attributes(status: "skipped", disabled: true)

        notices = schedules.claim_disabled_notices(now: Time.now + 120)
        expect(notices.map { |notice| [notice[:id], notice[:kind], notice[:count]] })
          .to contain_exactly([failing.id, "failed", 1], [run_now.id, "skipped", 1])
        expect(notices.find { |notice| notice[:id] == run_now.id }[:session_id]).to eq(other)
      end
    end

    it "is not left by a skip within budget, an owner's disable, or a date one-off that fails" do
      Dir.mktmpdir("schedules-notice-none") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        other = session(dir).id
        schedules = store(dir)
        within = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 3)
        owner = schedules.add(target: anchor, prompt: "Owner", recurrence: every("1h"))
        one_off = schedules.add(target: other, prompt: "Once", recurrence: described_class.recurrence(date: "2026-11-20T09:00"),
                                max_failures: 1)
        busy(dir, anchor)
        gone(dir, other)
        schedules.disable(owner.id)

        schedules.tick(now: Time.now + 120)
        expect(schedules.lookup(within.id)).to have_attributes(enabled: true, skips: 1)
        expect(schedules.lookup(one_off.id).enabled).to be(false)
        expect([within, owner, one_off].map { |entry| stored_notice(schedules, entry.id) }).to eq([nil, nil, nil])
        expect(schedules.claim_disabled_notices).to eq([])
      end
    end

    it "returns [] and keeps the notice while another holds the lock, telling the caller so" do
      Dir.mktmpdir("schedules-notice-locked") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 1)
        busy(dir, anchor)
        schedules.tick(now: Time.now + 120)

        File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          held = []
          expect(schedules.claim_disabled_notices(on_lock_held: -> { held << true })).to eq([])
          expect(held).to eq([true])
        end
        expect(stored_notice(schedules, entry.id)).not_to be_nil
        expect(schedules.claim_disabled_notices(on_lock_held: -> { raise "not held" }).map { |notice| notice[:id] }).to eq([entry.id])
        expect(schedules.claim_disabled_notices(on_lock_held: -> { raise "no notice: not held" })).to eq([])
      end
    end

    it "drops without returning a notice whose entry is on again, or one older than a day" do
      Dir.mktmpdir("schedules-notice-drop") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        on_again = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 1)
        old = schedules.add(target: anchor, prompt: "Old", recurrence: every("1h"), max_skips: 1)
        at = Time.now
        schedules.send(:write_under_lock) do |file|
          file.entries.map! do |stored|
            notice = { kind: "skipped", count: 1, reason: "busy" }
            if stored.id == on_again.id
              # An older chi's enable: on again, the notice still there.
              stored.with(disabled_notice: notice.merge(at: at.utc.iso8601))
            else
              stored.with(enabled: false, skips: 1, disabled_notice: notice.merge(at: (at - 86_401).utc.iso8601))
            end
          end
        end

        expect(schedules.claim_disabled_notices(now: at)).to eq([])
        expect([on_again, old].map { |entry| stored_notice(schedules, entry.id) }).to eq([nil, nil])
      end
    end

    it "is cleared by the owner's enable" do
      Dir.mktmpdir("schedules-notice-enable") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 1)
        busy(dir, anchor)
        schedules.tick(now: Time.now + 120)
        expect(stored_notice(schedules, entry.id)).not_to be_nil

        schedules.enable(entry.id)
        expect(stored_notice(schedules, entry.id)).to be_nil
        expect(schedules.claim_disabled_notices).to eq([])
      end
    end

    it "writes nothing when no entry has a notice" do
      Dir.mktmpdir("schedules-notice-quiet") do |root|
        dir = File.join(root, "sessions")
        schedules = store(dir)
        schedules.add(target: session(dir).id, prompt: "Audit", recurrence: every("1m"))
        before = File.read(schedules.path)
        expect(schedules).not_to receive(:write)

        expect(schedules.claim_disabled_notices).to eq([])
        expect(File.read(schedules.path)).to eq(before)
      end
    end
  end

  it "returns nil from cancel, enable and disable for an entry gone before the lock, and the changed entry else" do
    Dir.mktmpdir("schedules-change-gone") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      anchor = session(dir).id
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      expect(schedules.disable(entry.id)).to have_attributes(id: entry.id, enabled: false, last_result: "disabled")
      expect(schedules.enable(entry.id)).to have_attributes(id: entry.id, enabled: true, last_result: "enabled")

      allow(schedules).to receive(:write_under_lock).and_wrap_original do |original, &block|
        File.write(schedules.path, JSON.generate(JSON.parse(File.read(schedules.path)).merge("schedules" => [])))
        original.call(&block)
      end
      expect([schedules.cancel(entry.id), schedules.enable(entry.id), schedules.disable(entry.id)]).to eq([nil, nil, nil])
    end
  end

  describe "the run history (`history`, chi schedule show)" do
    def gone(dir, id)
      FileUtils.rm_f(Samagotchi::Session.session_file(id, state_dir: dir))
      FileUtils.rm_rf(Samagotchi::Session.session_dir(id, state_dir: dir))
    end

    # A message waits, and another start is on its way: the tick makes none.
    def busy(dir, id)
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_return(:starting)
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(id, state_dir: dir), prompt: "wait for me")
    end

    def rows(schedules, id) = schedules.lookup(id).history.map { |row| row.slice(:status, :detail, :session_id) }

    it "writes one skipped row per skip, its detail saying when the budget turned it off" do
      Dir.mktmpdir("schedules-history-skip") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 2)
        expect(entry.history).to eq([])
        busy(dir, anchor)
        at = Time.now + 120
        schedules.tick(now: at)
        expect(schedules.lookup(entry.id).history).to eq([
          { at: at.utc.iso8601, status: "skipped", detail: "a prompt is queued for it", session_id: anchor }
        ])

        schedules.tick(now: at + 60)
        expect(rows(schedules, entry.id).last).to eq(status: "skipped", detail: "disabled: a prompt is queued for it",
                                                     session_id: anchor)
        expect(schedules.lookup(entry.id).history.size).to eq(2)
      end
    end

    it "writes one fired row when a firing settles, none while it is pending" do
      Dir.mktmpdir("schedules-history-fired") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1d"), mode: "same")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "turn" })
        )
        started_at = Time.iso8601(entry.next_due) + 1
        expect(schedules.tick(now: started_at).outcomes.first.status).to eq("pending")
        expect(schedules.lookup(entry.id).history).to eq([])

        saved = Samagotchi::Session.load(anchor, state_dir: dir)
        saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (started_at + 1).iso8601, enqueued_id: "turn")
        saved.save(state_dir: dir)
        schedules.tick(now: started_at + 2)
        schedules.tick(now: started_at + 3)

        expect(rows(schedules, entry.id)).to eq([{ status: "fired", detail: "turn completed", session_id: anchor }])
      end
    end

    it "writes one failed row per failure" do
      Dir.mktmpdir("schedules-history-failed") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 2)
        gone(dir, anchor)
        2.times { schedules.tick(now: Time.now + 120) }

        expect(rows(schedules, entry.id).map { |row| row.slice(:status, :detail) }).to eq([
          { status: "failed", detail: "the chain is gone" },
          { status: "failed", detail: "disabled: the chain is gone" }
        ])
      end
    end

    it "writes one missed row for an occurrence catch_up: none passes over" do
      Dir.mktmpdir("schedules-history-missed") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), catch_up: "none")
        schedules.tick(now: Time.iso8601(entry.next_due) + 180)

        expect(rows(schedules, entry.id)).to eq([{ status: "missed", detail: "past its time", session_id: anchor }])
      end
    end

    it "writes the owner's disable and enable, and a run-now refusal of a disabled entry without moving its counters" do
      Dir.mktmpdir("schedules-history-owner") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1h"))
        schedules.disable(entry.id)
        busy(dir, anchor)
        expect(schedules.run_now(entry.id).status).to eq("skipped")
        schedules.enable(entry.id)

        expect(rows(schedules, entry.id)).to eq([
          { status: "disabled", detail: nil, session_id: nil },
          { status: "skipped", detail: "a prompt is queued for it", session_id: anchor },
          { status: "enabled", detail: nil, session_id: nil }
        ])
        expect(schedules.lookup(entry.id).skips).to eq(0)
      end
    end

    it "keeps the last 20 rows, newest last, each detail clipped, read back with symbol keys" do
      Dir.mktmpdir("schedules-history-cap") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 100)
        busy(dir, anchor)
        long = "x" * 500
        allow(schedules).to receive(:check).and_return([:skip, long])
        25.times { |step| schedules.tick(now: Time.now + 120 + step) }

        history = schedules.lookup(entry.id).history
        expect(history.size).to eq(described_class::HISTORY_MAX)
        expect(history.map { |row| row[:at] }).to eq(history.map { |row| row[:at] }.sort)
        expect(history.first[:detail].length).to eq(described_class::DETAIL_MAX)
        stored = JSON.parse(File.read(schedules.path))["schedules"].first["history"]
        expect(stored.first.keys).to eq(%w[at status detail session_id])
      end
    end
  end

  it "edits nothing and returns nil for an entry gone before the lock" do
    Dir.mktmpdir("schedules-edit-gone") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      entry = schedules.add(target: session(dir).id, prompt: "Audit", recurrence: every("1m"))
      allow(schedules).to receive(:write_under_lock).and_wrap_original do |original, &block|
        File.write(schedules.path, JSON.generate(JSON.parse(File.read(schedules.path)).merge("schedules" => [])))
        original.call(&block)
      end

      expect(schedules.edit(entry.id, title: "New")).to be_nil
      expect(schedules.entries(include_disabled: true)).to eq([])
    end
  end

  it "writes no owner row for an enable of an enabled entry or a disable of a disabled one" do
    Dir.mktmpdir("schedules-change-noop-row") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      entry = schedules.add(target: session(dir).id, prompt: "Audit", recurrence: every("1m"))
      schedules.enable(entry.id)
      2.times { schedules.disable(entry.id) }
      2.times { schedules.enable(entry.id) }

      expect(schedules.lookup(entry.id).history.map { |row| row[:status] }).to eq(%w[disabled enabled])
    end
  end

  it "resets skips and failures when a schedule is enabled again" do
    Dir.mktmpdir("schedules-enable-reset") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_skips: 2)
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(anchor, state_dir: dir), prompt: "wait for me")
      2.times { schedules.tick(now: Time.now + 120) }
      expect(schedules.lookup(entry.id)).to have_attributes(enabled: false, skips: 2)

      schedules.enable(entry.id)
      expect(schedules.lookup(entry.id)).to have_attributes(enabled: true, skips: 0, failures: 0)
      expect(schedules.tick(now: Time.now + 120).outcomes.first).to have_attributes(status: "skipped", disabled: false)
      expect(schedules.lookup(entry.id)).to have_attributes(enabled: true, skips: 1)
    end
  end

  it "prunes the links behind the kept window with their delegates, never the anchor" do
    Dir.mktmpdir("schedules-prune") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 3)

      schedules.tick(now: Time.now + 120)
      first = schedules.lookup(entry.id).head
      complete_pending(dir, schedules, entry.id)
      child = session(dir, parent: first, delegate: true)
      Samagotchi::ArchiveStore.archive(child.id, state_dir: dir)
      # Three more firings: run_now fires whatever the clock says, so the
      # window is tested against a real chain length.
      3.times do
        set_idle(dir, schedules.lookup(entry.id).head)
        schedules.run_now(entry.id)
        complete_pending(dir, schedules, entry.id)
      end

      head = schedules.lookup(entry.id).head
      ids = Samagotchi::Session.list(state_dir: dir, include_archived: true).map(&:id)
      expect(ids).to include(anchor, head)
      expect(ids).not_to include(first)
      expect(ids).not_to include(child.id)
      expect(Samagotchi::SessionChain.latest(head, state_dir: dir)).to eq(head)
    end
  end

  it "keeps pruning after the first deletion: the gone link behind the window is skipped, not a stop" do
    Dir.mktmpdir("schedules-prune-again") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)

      heads = []
      6.times do
        set_idle(dir, schedules.lookup(entry.id).head)
        schedules.run_now(entry.id)
        complete_pending(dir, schedules, entry.id)
        heads << schedules.lookup(entry.id).head
      end

      ids = Samagotchi::Session.list(state_dir: dir, include_archived: true).map(&:id)
      # The first prune (third firing) deleted the first link; the fourth,
      # fifth and sixth each deleted the next one, past the gone link behind
      # them: only the anchor and the two-link window are left.
      expect(ids).to contain_exactly(anchor, *heads.last(2))

      # The anchor stays the chain's address: last:, a send and a note reach
      # the head over the pruned links; the raw graph still ends at the anchor.
      head = heads.last
      expect(Samagotchi::SessionChain.resolve("last:#{anchor}", state_dir: dir)).to eq(head)
      expect(Samagotchi::InboxDelivery::Head.resolve(:send, anchor, state_dir: dir).to_h)
        .to eq(id: head, asked: anchor, via: :head)
      expect(Samagotchi::SessionChain.next_of(anchor, state_dir: dir)).to be_nil
      expect(Samagotchi::SessionChain::Links.new(state_dir: dir).chain(anchor)).to eq([anchor])

      # Cancelling the schedule ends the bridge: cancel says so, naming the
      # newest link, and last:<anchor> dead-ends at the anchor again.
      cancelled = schedules.cancel(entry.id)
      expect(cancelled.id).to eq(entry.id)
      expect(cancelled.newest).to eq(head)
      expect(cancelled.warning)
        .to eq("#{anchor[0, 8]}'s chain was pruned; its newest link is #{head[0, 8]} — send there from now on.")
      expect(Samagotchi::SessionChain.resolve("last:#{anchor}", state_dir: dir)).to eq(anchor)
    end
  end

  # Schedules::Cancelled#warning: the cancel that takes away the last bridge
  # over a pruned anchor's gap (docs/scheduling.md, "Keeping the chain short").
  describe "cancel on a pruned anchor" do
    # A, B continues A, C continues B; A and B archived, B's file and folder
    # gone (a prune's work). Each entry is added on A, then its head planted.
    def pruned_chain(dir, archive_anchor: true, delete_middle: true)
      a = session(dir).id
      b = session(dir, continues: a).id
      c = session(dir, continues: b).id
      Samagotchi::ArchiveStore.archive(a, state_dir: dir) if archive_anchor
      Samagotchi::ArchiveStore.archive(b, state_dir: dir)
      if delete_middle
        FileUtils.rm_rf(Samagotchi::Session.session_dir(b, state_dir: dir))
        FileUtils.rm_f(Samagotchi::Session.session_file(b, state_dir: dir))
      end
      [a, c]
    end

    def add_with_head(schedules, anchor, head, prompt: "Audit")
      entry = schedules.add(target: anchor, prompt: prompt, recurrence: every("1h"))
      data = JSON.parse(File.read(schedules.path))
      data["schedules"].find { |record| record["id"] == entry.id }["head"] = head
      File.write(schedules.path, JSON.generate(data))
      entry
    end

    def warning(anchor, newest)
      "#{anchor[0, 8]}'s chain was pruned; its newest link is #{newest[0, 8]} — send there from now on."
    end

    def forward(dir, anchor) = Samagotchi::SessionChain::Links.new(state_dir: dir).anchor_forward(anchor)

    it "warns, naming the newest link, when the cancelled entry was the last bridge, disabled too" do
      Dir.mktmpdir("schedules-cancel-pruned") do |root|
        dir = File.join(root, "sessions")
        a, c = pruned_chain(dir)
        schedules = store(dir)
        entry = add_with_head(schedules, a, c)
        schedules.disable(entry.id)
        expect(forward(dir, a)).to eq(c)

        cancelled = schedules.cancel(entry.id)
        expect(cancelled).to have_attributes(id: entry.id, newest: c, warning: warning(a, c))
        expect(schedules.entries(include_disabled: true)).to be_empty
        expect(forward(dir, a)).to be_nil
      end
    end

    it "warns only at the last of two bridging entries, and over a never-fired sibling" do
      Dir.mktmpdir("schedules-cancel-pruned") do |root|
        dir = File.join(root, "sessions")
        a, c = pruned_chain(dir)
        schedules = store(dir)
        first = add_with_head(schedules, a, c)
        second = add_with_head(schedules, a, c, prompt: "Weekly")

        expect(schedules.cancel(first.id).warning).to be_nil
        expect(schedules.cancel(second.id).warning).to eq(warning(a, c))

        never = schedules.add(target: a, prompt: "Never fired", recurrence: every("1h"))
        bridge = add_with_head(schedules, a, c, prompt: "Bridge")
        expect(schedules.cancel(bridge.id).warning).to eq(warning(a, c))
        expect(schedules.cancel(never.id).warning).to be_nil
      end
    end

    it "says nothing when the anchor is not archived or its successor still exists" do
      Dir.mktmpdir("schedules-cancel-pruned") do |root|
        dir = File.join(root, "sessions")
        a, c = pruned_chain(dir, archive_anchor: false)
        schedules = store(dir)
        expect(schedules.cancel(add_with_head(schedules, a, c).id).warning).to be_nil

        a, c = pruned_chain(dir, delete_middle: false)
        cancelled = schedules.cancel(add_with_head(schedules, a, c).id)
        expect(cancelled).to have_attributes(newest: nil, warning: nil)
      end
    end

    it "says nothing when the cancelled entry's head is gone or it never fired" do
      Dir.mktmpdir("schedules-cancel-pruned") do |root|
        dir = File.join(root, "sessions")
        a, = pruned_chain(dir)
        schedules = store(dir)
        expect(schedules.cancel(add_with_head(schedules, a, SecureRandom.uuid).id).warning).to be_nil
        expect(schedules.cancel(schedules.add(target: a, prompt: "Audit", recurrence: every("1h")).id).warning).to be_nil
      end
    end

    it "says nothing for a record that doesn't read, removed by its id" do
      Dir.mktmpdir("schedules-cancel-pruned") do |root|
        dir = File.join(root, "sessions")
        a, c = pruned_chain(dir)
        schedules = store(dir)
        FileUtils.mkdir_p(File.dirname(schedules.path))
        File.write(schedules.path, JSON.generate("version" => 1, "schedules" => [{ "id" => "bad1", "anchor" => a, "head" => c }]))

        cancelled = schedules.cancel("bad1")
        expect(cancelled).to be_truthy
        expect(cancelled).to have_attributes(id: "bad1", warning: nil)
      end
    end
  end

  it "falls back to the anchor when the head is gone, and forwards nothing then" do
    Dir.mktmpdir("schedules-head-gone") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
      set_idle(dir, anchor)
      schedules.run_now(entry.id)
      complete_pending(dir, schedules, entry.id)
      head = schedules.lookup(entry.id).head
      # The head deleted by hand (the protection refuses it through chi).
      FileUtils.rm_f(Samagotchi::Session.session_file(head, state_dir: dir))
      FileUtils.rm_rf(Samagotchi::Session.session_dir(head, state_dir: dir))

      expect(Samagotchi::SessionChain.resolve("last:#{anchor}", state_dir: dir)).to eq(anchor)
      outcome = schedules.run_now(entry.id)
      expect(outcome).to have_attributes(status: "failed", detail: "archived")
    end
  end

  it "never prunes the links that came before the schedule's anchor" do
    Dir.mktmpdir("schedules-anchor-history") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      root = session(dir).id
      middle = session(dir, continues: root).id
      anchor = session(dir, continues: middle).id
      # The user's own history, archived before the schedule ever existed.
      Samagotchi::ArchiveStore.archive(root, state_dir: dir)
      Samagotchi::ArchiveStore.archive(middle, state_dir: dir)

      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
      4.times do |step|
        set_idle(dir, schedules.lookup(entry.id).head)
        expect(schedules.tick(now: Time.now + 120 + (step * 120)).outcomes.first.status).to eq("pending")
        complete_pending(dir, schedules, entry.id)
      end

      ids = Samagotchi::Session.list(state_dir: dir, include_archived: true).map(&:id)
      expect(ids).to include(root, middle, schedules.lookup(entry.id).head)

      # The head still walks its own chain: the pruned links are behind it,
      # never in front of it.
      head = schedules.lookup(entry.id).head
      expect(Samagotchi::SessionChain.latest(head, state_dir: dir)).to eq(head)
    end
  end

  it "deletes a delegate before the link above it, so a refused child leaves that link standing" do
    Dir.mktmpdir("schedules-prune-order") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 1)

      schedules.tick(now: Time.now + 120)
      first = schedules.lookup(entry.id).head
      complete_pending(dir, schedules, entry.id)
      child = session(dir, parent: first, delegate: true)
      Samagotchi::ArchiveStore.archive(child.id, state_dir: dir)
      # The child's delete is refused (its worker is still there).
      allow(Samagotchi::SessionManager).to receive(:delete_session).and_call_original
      allow(Samagotchi::SessionManager).to receive(:delete_session).with(child.id, hash_including(state_dir: dir)) do
        raise Samagotchi::SessionManager::DeleteRefused.new(child.id, :worker_running)
      end

      set_idle(dir, first)
      outcome = schedules.tick(now: Time.now + 240).outcomes.first
      expect(outcome.status).to eq("pending")
      complete_pending(dir, schedules, entry.id)

      # Children first: the child does not go, so its link is untouched and
      # still archived. Deleting the link first would leave a delegate under
      # a link that no longer exists, unreachable by the next firing.
      expect(archived?(dir, first)).to be(true)
      expect(Samagotchi::Session.exist?(child.id, state_dir: dir)).to be(true)
      expect(schedules.lookup(entry.id).failures).to eq(0)
    end
  end

  it "leaves a link whose subtree still has a worker, and prunes it once the worker is gone" do
    Dir.mktmpdir("schedules-prune-owner") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)

      schedules.tick(now: Time.now + 120)
      first = schedules.lookup(entry.id).head          # still inside the window
      complete_pending(dir, schedules, entry.id)
      set_idle(dir, first)
      schedules.tick(now: Time.now + 240)
      complete_pending(dir, schedules, entry.id)
      head = schedules.lookup(entry.id).head

      child = session(dir, parent: first, delegate: true)
      Samagotchi::ArchiveStore.archive(child.id, state_dir: dir)
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(child.id, state_dir: dir), kind: "worker")

      # This firing pushes `first` out of the window: its subtree has a worker,
      # so nothing in it is deleted.
      set_idle(dir, head)
      expect(schedules.tick(now: Time.now + 480).outcomes.first.status).to eq("pending")
      complete_pending(dir, schedules, entry.id)
      # Nothing in that subtree is deleted while a worker owns part of it.
      expect(archived?(dir, first)).to be(true)
      expect(Samagotchi::Session.exist?(child.id, state_dir: dir)).to be(true)

      lock.release
      set_idle(dir, schedules.lookup(entry.id).head)
      schedules.run_now(entry.id)
      complete_pending(dir, schedules, entry.id)
      expect(archived?(dir, first)).to be(false)
      expect(Samagotchi::Session.exist?(child.id, state_dir: dir)).to be(false)
    end
  end

  it "prunes a link only when its whole subtree is archived" do
    Dir.mktmpdir("schedules-prune-open") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)

      schedules.tick(now: Time.now + 120)
      first = schedules.lookup(entry.id).head
      complete_pending(dir, schedules, entry.id)
      child = session(dir, parent: first, delegate: true)
      set_idle(dir, first)
      schedules.tick(now: Time.now + 240) # archives `first` and its delegate
      complete_pending(dir, schedules, entry.id)
      Samagotchi::ArchiveStore.unarchive(child.id, state_dir: dir)

      # `first` is now behind the window, but one of its descendants is not
      # archived: nothing in that subtree is deleted.
      set_idle(dir, schedules.lookup(entry.id).head)
      expect(schedules.tick(now: Time.now + 360).outcomes.first.status).to eq("pending")
      complete_pending(dir, schedules, entry.id)
      expect(archived?(dir, first)).to be(true)
      expect(Samagotchi::Session.exist?(child.id, state_dir: dir)).to be(true)

      # Archive the delegate too and the whole subtree goes, children first.
      Samagotchi::ArchiveStore.archive(child.id, state_dir: dir)
      set_idle(dir, schedules.lookup(entry.id).head)
      schedules.run_now(entry.id)
      complete_pending(dir, schedules, entry.id)
      expect(archived?(dir, first)).to be(false)
      expect(Samagotchi::Session.exist?(child.id, state_dir: dir)).to be(false)
    end
  end

  it "keeps everything with keep_links 0" do
    Dir.mktmpdir("schedules-keep-all") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 0)
      3.times do |step|
        set_idle(dir, schedules.lookup(entry.id).head)
        expect(schedules.tick(now: Time.now + 120 + (step * 120)).outcomes.first.status).to eq("pending")
        complete_pending(dir, schedules, entry.id)
      end
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).size).to eq(4)
    end
  end

  it "stops pruning when an archived link still has a worker, and records no failure" do
    Dir.mktmpdir("schedules-prune-stop") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
      schedules.tick(now: Time.now + 120)
      first = schedules.lookup(entry.id).head
      complete_pending(dir, schedules, entry.id)
      set_idle(dir, first)
      schedules.tick(now: Time.now + 240)
      complete_pending(dir, schedules, entry.id)
      # `first` is archived now but still inside the window; the next firing
      # pushes it out, and its worker refuses the delete.
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(first, state_dir: dir), kind: "worker")
      set_idle(dir, schedules.lookup(entry.id).head)
      outcome = schedules.tick(now: Time.now + 360).outcomes.first
      expect(outcome.status).to eq("pending")
      complete_pending(dir, schedules, entry.id)
      after = schedules.lookup(entry.id)
      expect(after.failures).to eq(0)
      expect(archived?(dir, first)).to be(true)
      lock.release
      set_idle(dir, schedules.lookup(entry.id).head)
      fired = schedules.run_now(entry.id)
      expect(fired.status).to eq("pending")
      complete_pending(dir, schedules, entry.id)
      expect(archived?(dir, first)).to be(false)
    end
  end

  # A link that can't go now holds the prune there: never skipped past
  # (the chain is not deleted around it), recorded on the entry (list and
  # show say it), logged once per link, tried again every tick.
  describe "a prune held at a link" do
    def fire(dir, schedules, entry)
      set_idle(dir, schedules.lookup(entry.id).head)
      schedules.run_now(entry.id)
      complete_pending(dir, schedules, entry.id)
      schedules.lookup(entry.id).head
    end

    def waiting(schedules, entry) = described_class::PrunePart.waiting(schedules.lookup(entry.id))
    def present?(dir, id) = Samagotchi::Session.exist?(id, state_dir: dir)
    def warned(name) = @warnings.count { |args| args[1] == name }

    def command(schedules, *argv)
      out = StringIO.new
      Samagotchi::ScheduleCommand.new(argv, stdout: out, stderr: StringIO.new, schedules: schedules).run
      out.string
    end

    before do
      allow(Process).to receive(:spawn).and_return(12_345)
      @warnings = []
      allow(Samagotchi::Log).to receive(:warn).and_wrap_original do |original, *args, **kw|
        @warnings << args
        original.call(*args, **kw)
      end
    end

    it "stops at a link whose transition lock is held, keeps every link after it, and goes on once it is free" do
      Dir.mktmpdir("schedules-prune-held") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
        first = fire(dir, schedules, entry)
        second = fire(dir, schedules, entry)

        holding_transition(first, state_dir: dir) do
          2.times { fire(dir, schedules, entry) } # both prunes reach `first`
          expect([present?(dir, first), present?(dir, second)]).to eq([true, true])
          expect(waiting(schedules, entry)).to have_attributes(
            link: first, reason: "session #{first[0, 8]} is busy with another change; try again in a moment"
          )
          expect(warned("prune_waiting")).to eq(1)
          expect(schedules.lookup(entry.id).failures).to eq(0)
        end

        # Nothing due: the tick tries the waiting prune again.
        schedules.tick(now: Time.now)
        expect([present?(dir, first), present?(dir, second)]).to eq([false, false])
        expect(waiting(schedules, entry)).to be_nil
        expect(present?(dir, anchor)).to be(true)
      end
    end

    it "keeps every link behind one whose file is damaged, logs it, and prunes them once it reads again" do
      Dir.mktmpdir("schedules-prune-damaged") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
        first = fire(dir, schedules, entry)
        second = fire(dir, schedules, entry)
        file = File.join(dir, "#{second}.json")
        third = fire(dir, schedules, entry)
        good = File.read(file)
        File.write(file, good[0, good.size / 2])

        fourth = fire(dir, schedules, entry)
        expect([first, second, third, fourth].map { |id| File.exist?(File.join(dir, "#{id}.json")) }).to eq([false, true, true, true])
        expect(schedules.lookup(entry.id)).to have_attributes(failures: 0, pending_turn_id: nil, enabled: true)
        expect(warned("prune_damaged")).to eq(1)

        File.write(file, good)
        fire(dir, schedules, entry)
        expect([present?(dir, second), present?(dir, third)]).to eq([false, false])
      end
    end

    it "stops at a link while the link after it is held" do
      Dir.mktmpdir("schedules-prune-next-held") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
        first = fire(dir, schedules, entry)
        second = fire(dir, schedules, entry)

        set_idle(dir, second)
        schedules.run_now(entry.id) # continues `second`: then the prune of `first` meets its hold
        holding_transition(second, state_dir: dir, kind: :delete) do
          complete_pending(dir, schedules, entry.id)
          expect(present?(dir, first)).to be(true)
          expect(waiting(schedules, entry)).to have_attributes(
            link: first, reason: "session #{second[0, 8]} is being deleted; try again in a moment"
          )
        end
      end
    end

    # The probed stall (audit r23, reader 4): another enabled schedule
    # anchored inside the chain protects its link for good.
    it "says where it waits when another schedule is anchored inside the chain, deleting nothing around it" do
      Dir.mktmpdir("schedules-prune-mid-anchor") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), keep_links: 2)
        first = fire(dir, schedules, entry)
        second = fire(dir, schedules, entry)
        other = schedules.add(target: first, prompt: "Watch the deps", recurrence: every("1h"))

        3.times { fire(dir, schedules, entry) }
        reason = "this session is the target of an enabled schedule; cancel it with chi schedule cancel #{other.id}"
        expect([present?(dir, first), present?(dir, second)]).to eq([true, true])
        expect(waiting(schedules, entry)).to have_attributes(link: first, reason: reason)
        expect(warned("prune_waiting")).to eq(1)
        expect(command(schedules, "list")).to include("pruning held at #{first[0, 8]}")
        expect(command(schedules, "show", entry.id)).to include("  pruning held at #{first[0, 8]}: #{reason}  (since ")
        expect(JSON.parse(File.read(schedules.path))["schedules"].find { |raw| raw["id"] == entry.id }["prune_waiting"])
          .to include("link" => first, "reason" => reason)

        schedules.cancel(other.id)
        schedules.tick(now: Time.now)
        expect([present?(dir, first), present?(dir, second)]).to eq([false, false])
        expect(waiting(schedules, entry)).to be_nil
        expect(command(schedules, "list")).not_to include("pruning held")
      end
    end
  end

  it "fires a same-mode entry by queueing a turn" do
    Dir.mktmpdir("schedules-same") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check the queue", recurrence: every("1m"), mode: described_class::SAME)
      delivered = nil
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |id, prompt:, **kwargs|
        delivered = { id: id, prompt: prompt, delivery: kwargs[:delivery], client_id: kwargs[:client_id] }
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "scheduled-turn" })
      end
      tick = schedules.tick(now: Time.now + 120)
      expect(tick.outcomes.first.status).to eq("pending")
      expect(delivered[:delivery]).to eq(Samagotchi::Delivery::QUEUE)
      expect(delivered[:client_id]).to eq(Samagotchi::ClientId.schedule(entry.id))
      expect(schedules.lookup(entry.id).last_result).to eq("queued a turn")
    end
  end

  # Pick 1 (R3, Q1): a schedule respects a stop, in both modes: a skip
  # (the stop's own words), nothing delivered, the stop kept.
  it "skips an entry whose session its owner stopped, in both modes" do
    Dir.mktmpdir("schedules-stopped") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      same = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: described_class::SAME)
      chain = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      Samagotchi::Session.mark_stopped(anchor, state_dir: dir)
      allow(Samagotchi::SessionManager).to receive(:deliver_turn)
      allow(Samagotchi::SessionContinue).to receive(:run)

      outcomes = schedules.tick(now: Time.now + 120).outcomes

      detail = Samagotchi::SessionManager::DeliverResult::STOPPED["detail"]
      expect(outcomes.map { |o| [o.id, o.status, o.detail] })
        .to contain_exactly([same.id, "skipped", detail], [chain.id, "skipped", detail])
      expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
      expect(Samagotchi::SessionContinue).not_to have_received(:run)
      expect(Samagotchi::Session.stopped_marker?(anchor, state_dir: dir)).to be(true)
      expect(schedules.lookup(same.id)).to have_attributes(skips: 1, failures: 0)
    end
  end

  # A stop that lands between the tick's check and the firing: deliver_turn
  # refuses the schedule's wake, and that counts as a skip, not a failure.
  it "names the stopped target, nothing for a running one, and never raises" do
    Dir.mktmpdir("schedules-stopped-target") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1h"))

      expect(schedules.stopped_target(entry)).to be_nil

      Samagotchi::Session.mark_stopped(anchor, state_dir: dir)
      expect(schedules.stopped_target(entry)).to eq(anchor)

      # An unreadable presence or a walk that fails is no stop, no line: the
      # question is a courtesy, never a check.
      allow(Samagotchi::WorkerPresence).to receive(:read).and_raise(StandardError)
      expect(schedules.stopped_target(entry)).to be_nil

      allow(Samagotchi::SessionChain::Links).to receive(:new).and_raise(StandardError)
      expect(schedules.stopped_target(entry)).to be_nil
    end
  end

  it "counts a same-mode firing deliver_turn refused as stopped as a skip" do
    Dir.mktmpdir("schedules-stopped-race") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: described_class::SAME)
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :refused, code: 409,
                                                      ack: Samagotchi::SessionManager::DeliverResult::STOPPED)
      )

      outcome = schedules.tick(now: Time.now + 120).outcomes.first

      expect(outcome).to have_attributes(status: "skipped", detail: Samagotchi::SessionManager::DeliverResult::STOPPED["detail"])
      expect(schedules.lookup(entry.id)).to have_attributes(skips: 1, failures: 0)
    end
  end

  it "waits for the tick lock and does not fire an entry the tick already reserved" do
    Dir.mktmpdir("schedules-run-now-lock") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      fired = 0
      allow(Samagotchi::SessionContinue).to receive(:run) do
        fired += 1
        double(id: anchor, first_turn_id: "scheduled-turn")
      end

      held = File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- fake tick holds the lock
      held.flock(File::LOCK_EX)
      running = Thread.new { schedules.run_now(entry.id) }
      sleep 0.2 # sleep-ok: run-now must wait for the fake tick's lock
      expect(running).to be_alive

      data = JSON.parse(File.read(schedules.path))
      data["schedules"].first.merge!(
        "due_was" => entry.next_due,
        "firing_since" => Time.iso8601(entry.next_due).utc.iso8601,
        "next_due" => (Time.iso8601(entry.next_due) + 60).utc.iso8601
      )
      File.write(schedules.path, JSON.generate(data))
      held.flock(File::LOCK_UN)
      held.close

      join!(running, "run-now reservation")
      outcome = running.value
      expect(outcome.status).to eq("pending")
      expect(outcome.detail).to include("already firing")
      expect(fired).to eq(0)
    ensure
      if held && !held.closed?
        held.flock(File::LOCK_UN)
        held.close
      end
      join!(running, "run-now reservation") if running
    end
  end

  it "refuses to wake an archived session in same mode" do
    Dir.mktmpdir("schedules-archived") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Wake", recurrence: every("1m"), mode: described_class::SAME)
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect([outcome.status, outcome.detail]).to eq(%w[failed archived])
      after = schedules.lookup(entry.id)
      expect(after.failures).to eq(1)
      expect(after.enabled).to be(true)
    end
  end

  # The tick's check passed; the chain was archived (retired) before the
  # firing's own look: the firing says "archived", as the check would.
  it "fails a chain firing whose end was archived after the check as archived, not gone" do
    Dir.mktmpdir("schedules-chain-archived") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::CHAIN)
      Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
      allow(Samagotchi::SessionContinue).to receive(:run)

      outcome = schedules.send(:fire_chain, entry, Samagotchi::SessionChain::Links.new(state_dir: dir))

      expect([outcome.status, outcome.detail]).to eq(%w[failed archived])
      expect(Samagotchi::SessionContinue).not_to have_received(:run)
    end
  end

  it "keys each chain entry whose target doesn't resolve on its own, not on a shared nil" do
    Dir.mktmpdir("schedules-chain-key") do |root|
      dir = File.join(root, "sessions")
      schedules = store(dir)
      first = schedules.add(target: session(dir).id, prompt: "A", recurrence: every("1m"), mode: described_class::CHAIN)
      second = schedules.add(target: session(dir).id, prompt: "B", recurrence: every("1m"), mode: described_class::CHAIN)
      [first, second].each do |entry|
        FileUtils.rm_f(Samagotchi::Session.session_file(entry.anchor, state_dir: dir))
        FileUtils.rm_rf(Samagotchi::Session.session_dir(entry.anchor, state_dir: dir))
      end
      links = Samagotchi::SessionChain::Links.new(state_dir: dir)

      keys = [first, second].map { |entry| schedules.send(:chain_key, links, entry) }

      expect(keys).to eq(["unresolved:#{first.id}", "unresolved:#{second.id}"])
    end
  end

  it "queues a same-mode turn into the chain's latest link after a human continue" do
    Dir.mktmpdir("schedules-same-continue") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      schedules.add(target: anchor, prompt: "Check the queue", recurrence: every("1m"), mode: described_class::SAME)
      # A person continues the session: the anchor is archived, the schedule's
      # head is still it. Reading the anchor literally would fail "archived"
      # every tick and disable the schedule after three of them.
      link = Samagotchi::SessionContinue.run(anchor, prompt: "carried on by hand", state_dir: dir)
      set_idle(dir, link.id) # the link is still marked running from its spawn
      delivered = []
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |id, prompt:, **kwargs|
        delivered << { id: id, prompt: prompt, delivery: kwargs[:delivery] }
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "scheduled-turn" })
      end

      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect([outcome.status, outcome.detail]).to eq(["pending", "queued a turn"])
      expect(delivered).to eq([{ id: link.id, prompt: "Check the queue", delivery: Samagotchi::Delivery::QUEUE }])
      expect(archived?(dir, anchor)).to be(true)
    end
  end

  it "keeps a same-mode entry's head at the link it last fired into" do
    Dir.mktmpdir("schedules-same-head") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: described_class::SAME)
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |_id, _prompt, **_kwargs|
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "scheduled-turn" })
      end

      schedules.tick(now: Time.now + 120)
      expect(schedules.lookup(entry.id).head).to eq(anchor)
      complete_pending(dir, schedules, entry.id)

      link = Samagotchi::SessionContinue.run(anchor, prompt: "by hand", state_dir: dir)
      set_idle(dir, link.id)
      expect(schedules.run_now(entry.id).status).to eq("pending")
      stored = schedules.lookup(entry.id)
      expect([stored.anchor, stored.head]).to eq([anchor, link.id])

      # The head, not the archived anchor, is what the next tick resolves from.
      complete_pending(dir, schedules, entry.id)
      set_idle(dir, link.id)
      expect(schedules.tick(now: Time.now + 240).outcomes.first.status).to eq("pending")
    end
  end

  # A person's continue of the chain's end (chi send --new --continues, web continue →)
  # writes its intent and archives the link before its successor is saved: a
  # tick in that moment sees an archived end. It is "not now", not a retired
  # chain.
  describe "a continue of the target in flight" do
    let(:successor) { "7b2d41aa-0000-4000-8000-000000000000" }
    let(:locks) { [] }

    after { locks.each(&:close) }

    def continuing(dir, id, successor_id, hold: true)
      folder = Samagotchi::Session.session_dir(id, state_dir: dir)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, Samagotchi::ContinueIntent::FILE), JSON.generate(successor_id: successor_id))
      return unless hold

      # The continue's lock, and its new link's (ContinueIntent.in_flight).
      [folder, FileUtils.mkdir_p(Samagotchi::Session.session_dir(successor_id, state_dir: dir)).first].each do |held|
        lock = File.open(File.join(held, Samagotchi::ContinueIntent::LOCK), File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose, closed after
        lock.flock(File::LOCK_EX)
        locks << lock
      end
    end

    %w[chain same].each do |mode|
      it "skips a #{mode} entry, moving no failure and firing nothing" do
        Dir.mktmpdir("schedules-continuing") do |root|
          dir = File.join(root, "sessions")
          allow(Process).to receive(:spawn).and_return(12_345)
          allow(Samagotchi::SessionManager).to receive(:deliver_turn)
          anchor = session(dir).id
          schedules = store(dir)
          entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode)
          Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
          continuing(dir, anchor, successor)

          outcome = schedules.tick(now: Time.now + 60).outcomes.first

          expect([outcome.status, outcome.detail]).to eq(["skipped", "session #{anchor[0, 8]} is being continued as #{successor}; retry at the next tick"])
          expect(schedules.lookup(entry.id)).to have_attributes(failures: 0, skips: 1, head: anchor, next_due: entry.next_due)
          expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).map(&:id)).to eq([anchor])
          expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
          expect(Process).not_to have_received(:spawn)
        end
      end
    end

    # No continue holds the lock: a crash. The tick repairs it before it
    # reads any session (its own listing repairs nothing).
    describe "left behind by a crash" do
      def crashed(root)
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME, max_failures: 1)
        Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
        continuing(dir, anchor, successor, hold: false)
        [dir, anchor, schedules, entry]
      end

      it "delivers to the session it brought back: with max_failures 1 the schedule stays on" do
        Dir.mktmpdir("schedules-continuing-stale") do |root|
          dir, anchor, schedules, entry = crashed(root)
          allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
            Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                          ack: { "enqueued_id" => "scheduled-turn" })
          )

          outcome = schedules.tick(now: Time.now + 60).outcomes.first

          expect(outcome).to have_attributes(status: "pending", detail: "queued a turn")
          expect(Samagotchi::SessionManager).to have_received(:deliver_turn).with(anchor, hash_including(prompt: "Audit"))
          expect(schedules.lookup(entry.id)).to have_attributes(enabled: true, failures: 0)
          expect(archived?(dir, anchor)).to be(false)
        end
      end

      it "run-now repairs a crashed continue before reading the chain" do
        Dir.mktmpdir("schedules-continuing-stale") do |root|
          dir, anchor, schedules, entry = crashed(root)
          allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
            Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                          ack: { "enqueued_id" => "scheduled-turn" })
          )

          outcome = schedules.run_now(entry.id)

          expect(outcome).to have_attributes(status: "pending", detail: "queued a turn")
          expect(Samagotchi::SessionManager).to have_received(:deliver_turn).with(anchor, hash_including(prompt: "Audit"))
          expect(schedules.lookup(entry.id)).to have_attributes(enabled: true, failures: 0)
          expect(archived?(dir, anchor)).to be(false)
        end
      end

      it "run-now repairs once with schedules.lock free" do
        Dir.mktmpdir("schedules-continuing-stale") do |root|
          dir, _anchor, schedules, entry = crashed(root)
          free = []
          allow(Samagotchi::SessionContinue).to receive(:repair_interrupted) do |state_dir:|
            expect(state_dir).to eq(dir)
            File.open(schedules.lock_path, File::RDWR | File::CREAT) { |lock| free << (lock.flock(File::LOCK_EX | File::LOCK_NB) == 0) }
          end

          schedules.run_now(entry.id)

          expect(free).to eq([true])
        end
      end

      it "is repaired once, with schedules.lock free, and only by a tick with something due" do
        Dir.mktmpdir("schedules-continuing-stale") do |root|
          dir, _anchor, schedules, = crashed(root)
          free = []
          allow(Samagotchi::SessionContinue).to receive(:repair_interrupted) do |state_dir:|
            expect(state_dir).to eq(dir)
            File.open(schedules.lock_path, File::RDWR | File::CREAT) { |lock| free << (lock.flock(File::LOCK_EX | File::LOCK_NB) == 0) }
          end

          schedules.tick(now: Time.now)
          schedules.tick(now: Time.now + 60, dry_run: true)
          expect(free).to eq([])
          schedules.tick(now: Time.now + 60)
          expect(free).to eq([true])
        end
      end
    end

    it "fires at the successor once it is saved, the intent still in place" do
      Dir.mktmpdir("schedules-continuing-saved") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME)
        Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
        saved = session(dir, continues: anchor).id
        continuing(dir, anchor, saved)
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                        ack: { "enqueued_id" => "scheduled-turn" })
        )

        outcome = schedules.tick(now: Time.now + 60).outcomes.first

        expect(outcome).to have_attributes(status: "pending", detail: "queued a turn")
        expect(Samagotchi::SessionManager).to have_received(:deliver_turn).with(saved, hash_including(prompt: "Audit"))
        expect(schedules.lookup(entry.id)).to have_attributes(head: saved, failures: 0)
      end
    end

    # The tick's listing saw a live target; the continue archived it before
    # the firing's own look at the files.
    it "skips a same-mode firing whose target was archived for a continue after the check" do
      Dir.mktmpdir("schedules-continuing-fire") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME)
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        expect(links.archived?(anchor)).to be(false)
        Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
        continuing(dir, anchor, successor)
        allow(Samagotchi::SessionManager).to receive(:deliver_turn)

        outcome = schedules.send(:fire_same, entry, links)

        expect([outcome.status, outcome.detail]).to eq(["skipped", "session #{anchor[0, 8]} is being continued as #{successor}; retry at the next tick"])
        expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
      end
    end

    # The target not archived (yet): the turn's own hold meets the
    # transition (DeliverResult::BUSY), a skip that moves no failure.
    it "skips a same-mode firing whose turn met a transition holding the target's lock" do
      Dir.mktmpdir("schedules-busy-fire") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME)
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        continuing(dir, anchor, successor)
        File.delete(File.join(Samagotchi::Session.session_dir(anchor, state_dir: dir), Samagotchi::ContinueIntent::FILE))

        outcome = schedules.send(:fire_same, entry, links)

        expect([outcome.status, outcome.detail])
          .to eq(["skipped", "session #{anchor[0, 8]} is busy with another change; try again in a moment"])
        expect(Samagotchi::SessionInbox.find_new_input_files(Samagotchi::Session.session_dir(anchor, state_dir: dir)))
          .to be_empty
      end
    end

    # The tick's listing saw a live target; a continue ended (its successor
    # saved, its intent gone) before the firing's own look: the stale
    # listing says "archived", a fresh walk says where the chain went.
    it "fires a same-mode entry into the successor of a continue that ended after the tick's listing" do
      Dir.mktmpdir("schedules-continued-fire") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME)
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        expect(links.latest(anchor)).to eq(anchor)
        Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
        saved = session(dir, continues: anchor).id
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                        ack: { "enqueued_id" => "scheduled-turn" })
        )

        outcome = schedules.send(:fire_same, entry, links)

        expect(outcome).to have_attributes(status: "pending", detail: "queued a turn")
        expect(Samagotchi::SessionManager).to have_received(:deliver_turn).with(saved, hash_including(prompt: "Audit"))
        expect(outcome.entry.head).to eq(saved)
      end
    end

    it "still fails a same-mode firing as archived when a fresh walk finds no successor either" do
      Dir.mktmpdir("schedules-retired-fire") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: described_class::SAME)
        links = Samagotchi::SessionChain::Links.new(state_dir: dir)
        expect(links.latest(anchor)).to eq(anchor)
        Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
        allow(Samagotchi::SessionManager).to receive(:deliver_turn)

        outcome = schedules.send(:fire_same, entry, links)

        expect([outcome.status, outcome.detail]).to eq(%w[failed archived])
        expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
      end
    end
  end

  it "records a run-now refusal, so a schedule that can never fire is disabled" do
    Dir.mktmpdir("schedules-run-now-record") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Wake", recurrence: every("1m"), mode: described_class::SAME)
      inbox = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      Samagotchi::SessionInbox.write_input(inbox, prompt: "a turn is queued")

      # Busy is a skip, counted the way a tick counts one, with the clock left
      # where it was: run-now is not a scheduled occurrence, so there is no
      # due_was to put back.
      expect(schedules.run_now(entry.id).status).to eq("skipped")
      expect(schedules.lookup(entry.id).skips).to eq(1)
      Samagotchi::SessionInbox.find_new_input_files(inbox).each { |file| File.delete(file) }

      Samagotchi::ArchiveStore.archive(anchor, state_dir: dir)
      3.times do
        outcome = schedules.run_now(entry.id)
        expect([outcome.status, outcome.detail]).to eq(%w[failed archived])
      end

      after = schedules.lookup(entry.id)
      expect([after.failures, after.skips, after.enabled, after.last_result]).to eq([3, 1, false, "archived"])
      expect(after.next_due).to eq(entry.next_due)
      expect(schedules.entries).to be_empty
    end
  end

  it "does not count a run-now refusal for an already-disabled schedule" do
    Dir.mktmpdir("schedules-disabled-run-now-refusal") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(anchor, state_dir: dir), prompt: "wait for me")
      schedules.disable(entry.id)

      outcome = schedules.run_now(entry.id)

      expect(outcome).to have_attributes(status: "skipped", disabled: false)
      expect(schedules.lookup(entry.id)).to have_attributes(enabled: false, skips: 0, failures: 0)
      expect(schedules.lookup(entry.id).last_result).to eq(outcome.detail)
    end
  end

  it "uses a weekday interval for a run-now pending turn's expiry window" do
    Dir.mktmpdir("schedules-run-now-weekday-window") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      now = Time.local(2026, 11, 10, 12)
      schedules = store(dir, now: now)
      entry = schedules.add(target: anchor, prompt: "Check",
                            recurrence: described_class.recurrence(weekday: now.to_date.cwday, time: "12:00"),
                            mode: described_class::SAME)
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => "scheduled-turn" })
      )

      expect(schedules.run_now(entry.id).status).to eq("pending")
      outcome = schedules.tick(now: now + described_class::PENDING_MIN_SECONDS + 1).outcomes.first

      expect(outcome).to have_attributes(status: "pending")
    end
  end

  it "does not fire an `every 30m` schedule at every tick" do
    Dir.mktmpdir("schedules-every") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      schedules.add(target: anchor, prompt: "Audit", recurrence: every("30m"))
      now = Time.now
      firings = 0
      8.times do |step|
        outcomes = schedules.tick(now: now + (step * 300)).outcomes
        firings += outcomes.count { |outcome| outcome.status == "pending" }
        complete_pending(dir, schedules, outcomes.find { |outcome| outcome.status == "pending" }&.id)
      end
      expect(firings).to eq(1)
    end
  end

  it "disables a `date` schedule once it has fired: there is no next occurrence" do
    Dir.mktmpdir("schedules-date") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "One thing", recurrence: described_class.recurrence(date: "2026-01-01T09:00"))

      expect(schedules.tick.outcomes.first.status).to eq("pending")

      stored = schedules.lookup(entry.id)
      expect([stored.enabled, stored.next_due]).to eq([false, nil])
      expect(schedules.entries).to be_empty
      expect(schedules.entries(include_disabled: true).map(&:last_result))
        .to eq(["new link #{stored.head[0, 8]}"])
    end
  end

  it "finds an entry by title for enable, disable and cancel" do
    Dir.mktmpdir("schedules-title") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", title: "Audit", recurrence: every("1h"))

      expect(schedules.disable("audit").id).to eq(entry.id)
      expect(schedules.entries).to be_empty
      expect(schedules.entries(include_disabled: true).first.enabled).to be(false)
      schedules.enable("Audit")
      expect(schedules.lookup("Audit").enabled).to be(true)
      expect(schedules.cancel("Audit").id).to eq(entry.id)
      expect(schedules.entries).to be_empty
    end
  end

  it "asks a live worker what it is busy with, and skips on each of those signals" do
    [["chain", { turn_running: true }, "a turn is running in it"],
     ["chain", { input_pending: true }, "a prompt is queued for it"],
     ["chain", { awaiting_continue: true }, "its step-limit question waits for an answer"],
     ["chain", { open_streams: 1 }, "a terminal or a web tab is open on it"],
     ["same", { turn_running: true }, "a turn is running in it"],
     ["same", { input_pending: true }, "a prompt is queued for it"],
     ["same", { awaiting_continue: true }, "its step-limit question waits for an answer"]].each do |mode, snapshot, reason|
      Dir.mktmpdir("schedules-live-worker") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        session_dir = Samagotchi::Session.session_dir(anchor, state_dir: dir)
        Samagotchi::WorkerSidecar.new(port: 9, session_id: anchor, pid: Process.pid,
                                      features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE]).write(session_dir)
        lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, snapshot]))

        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode)
        outcome = schedules.tick(now: Time.now + 120).outcomes.first

        expect([outcome.status, outcome.detail]).to eq(["skipped", reason])
        expect(schedules.lookup(entry.id).skips).to eq(1)
        lock.release
      end
    end
  end

  # A session whose live worker waits for an answer (an approval, a cap, the
  # step limit): nobody is late, so nothing counts, however long it takes.
  describe "a session that waits for the owner's answer" do
    let(:root) { Dir.mktmpdir("schedules-waiting-answer") }
    let(:dir) { File.join(root, "sessions") }
    let(:id) { session(dir).id }
    let(:session_dir) { Samagotchi::Session.session_dir(id, state_dir: dir) }
    let(:schedules) { store(dir) }
    let(:question_words) { "a question in it waits for your answer" }
    let(:step_limit_words) { "its step-limit question waits for an answer" }
    let(:code) { "waiting_for_answer" }
    let(:six_hours) { described_class::PENDING_MAX_SECONDS }

    before do
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "turn" })
      )
    end

    after do
      @lock&.release
      FileUtils.rm_rf(root)
    end

    # A live worker that says +activity+ is what it does; no "activity"
    # feature is an older chi's.
    def worker(activity, features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE])
      @lock ||= Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      Samagotchi::WorkerSidecar.new(port: 9, session_id: id, pid: Process.pid, features: features).write(session_dir)
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, activity]))
    end

    def worker_gone
      @lock.release
      @lock = nil
    end

    def update_session
      saved = Samagotchi::Session.load(id, state_dir: dir)
      yield saved
      saved.save(state_dir: dir)
    end

    # No status: an older chi's file.
    def ask(at:, kind: "approval", status: "pending")
      update_session do |saved|
        saved.pending_question = Samagotchi::PendingQuestion.new(id: "question", kind: kind, created_at: at.iso8601(3), status: status)
      end
    end

    def answered = update_session { |saved| saved.pending_question = nil }

    def turn_ended(outcome, at:, **)
      update_session do |saved|
        saved.last_turn = Samagotchi::LastTurn.new(outcome: outcome, ended_at: at.iso8601(3), enqueued_id: "turn", **)
      end
    end

    def add(recurrence = every("1m"), mode: "same", **)
      schedules.add(target: id, prompt: "Audit", recurrence: recurrence, mode: mode, **)
    end

    def one_off = described_class.recurrence(date: (Time.now + 3600).strftime("%Y-%m-%d %H:%M"))

    def due(entry) = Time.iso8601(entry.next_due) + 1
    def tick(at) = schedules.tick(now: at).outcomes.first
    def stored(entry) = schedules.lookup(entry.id)

    [["turn_running", { turn_running: true }, "approval", "a question in it waits for your answer"],
     ["awaiting_continue", { awaiting_continue: true }, "continue", "its step-limit question waits for an answer"],
     # A command's own question, with no turn.
     ["nothing (a command asks)", {}, "hook", "a question in it waits for your answer"]].each do |signal, activity, kind, words|
      %w[same chain].each do |mode|
        it "never turns a #{mode} schedule off while the worker says #{signal}" do
          entry = add(mode: mode)
          worker(activity)
          ask(at: Time.now, kind: kind)

          13.times { |n| expect(tick(due(entry) + (n * 300))).to have_attributes(status: "skipped", detail: words, code: code) }

          expect(stored(entry)).to have_attributes(enabled: true, skips: 0, failures: 0, last_result: words, disabled_notice: nil,
                                                   next_due: entry.next_due)
          expect(stored(entry).history).to eq([{ at: due(entry).utc.iso8601, status: "skipped", detail: words, session_id: id, code: code }])
        end
      end
    end

    it "leaves the skips counted before, shows none on the page, and keeps an entry at its budget on" do
      entry = add(max_skips: 4)
      worker({ turn_running: true })
      3.times { |n| tick(due(entry) + n) }
      expect(stored(entry)).to have_attributes(skips: 3, last_result: "skipped")
      expect(described_class.session_marks(state_dir: dir).fetch(id).first).to include(skips: 3)

      ask(at: Time.now)
      tick(due(entry) + 300)
      expect(stored(entry)).to have_attributes(skips: 3, enabled: true)
      marks = described_class.session_marks(state_dir: dir).fetch(id)
      expect(marks.first).to include(skips: 0, reason: nil)
      expect(described_class.shown_marks(marks, stopped: false)).to eq([])

      schedules.edit(entry.id, max_skips: 3)
      tick(due(entry) + 600)
      expect(stored(entry)).to have_attributes(skips: 3, max_skips: 3, enabled: true, disabled_notice: nil)
    end

    it "still counts a running turn that asks nothing" do
      entry = add
      worker({ turn_running: true })
      expect(tick(due(entry))).to have_attributes(status: "skipped", detail: "a turn is running in it", code: nil)
      expect(stored(entry).skips).to eq(1)
    end

    it "takes a question with no status as open, and one that is cancelled as none" do
      entry = add
      worker({ turn_running: true })
      ask(at: Time.now, status: nil)
      expect(tick(due(entry)).code).to eq(code)
      ask(at: Time.now, status: "cancelled")
      expect(tick(due(entry) + 300)).to have_attributes(status: "skipped", detail: "a turn is running in it", code: nil)
      expect(stored(entry).skips).to eq(1)
    end

    it "counts the skips of a step-limit offer with no open question: nobody can answer it" do
      entry = add
      worker({ awaiting_continue: true })
      12.times { |n| expect(tick(due(entry) + (n * 300))).to have_attributes(detail: step_limit_words, code: nil) }
      expect(stored(entry)).to have_attributes(enabled: false, skips: 12)
    end

    it "looks at the open question before a message queued behind it" do
      entry = add
      worker({ input_pending: true, awaiting_continue: true })
      ask(at: Time.now)
      expect(tick(due(entry))).to have_attributes(status: "skipped", detail: question_words, code: code)
      expect(stored(entry).skips).to eq(0)
    end

    it "fires at the next tick after the answer" do
      entry = add
      worker({ turn_running: true })
      ask(at: Time.now)
      tick(due(entry))
      answered
      worker({})
      expect(tick(due(entry) + 300)).to have_attributes(status: "pending", detail: "queued a turn")
    end

    it "skips an older worker's session with a question in same mode, and queues no turn behind it" do
      entry = add
      worker({}, features: ["restart"])
      ask(at: Time.now, kind: "continue")
      expect(tick(due(entry))).to have_attributes(status: "skipped", detail: step_limit_words, code: code)
      expect(stored(entry).skips).to eq(0)
      expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
    end

    it "keeps a one-off whose moment came on, and tries it again" do
      entry = add(one_off)
      worker({ turn_running: true })
      ask(at: Time.now)
      2.times { |n| expect(tick(due(entry) + (n * 300)).code).to eq(code) }
      expect(stored(entry)).to have_attributes(enabled: true, next_due: entry.next_due, skips: 0)

      answered
      worker({})
      expect(tick(due(entry) + 600).status).to eq("pending")
    end

    it "brings back a one-off whose firing met the question after the tick's check" do
      entry = add(one_off)
      fired = schedules.send(:advance, stored(entry), due(entry))
      expect(fired).to have_attributes(enabled: false, next_due: nil)
      expect(schedules.send(:skipped, fired, question_words, now: due(entry), code: code))
        .to have_attributes(enabled: true, firing_since: nil, firing_token: nil, skips: 0)
    end

    it "refuses a run-now without counting it, and writes nothing on a dry run" do
      entry = add
      worker({ turn_running: true })
      ask(at: Time.now)
      before = File.read(schedules.path)
      expect(schedules.tick(dry_run: true, now: due(entry)).outcomes.first).to have_attributes(status: "skipped", code: code)
      expect(File.read(schedules.path)).to eq(before)

      expect(schedules.run_now(entry.id)).to have_attributes(status: "skipped", detail: question_words, code: code)
      expect(stored(entry)).to have_attributes(skips: 0, enabled: true)
    end

    describe "in the schedule's own turn" do
      # Fires +entry+ and leaves its turn waiting for an answer.
      def fire_and_ask(entry)
        started = due(entry)
        expect(tick(started).status).to eq("pending")
        worker({ turn_running: true })
        ask(at: started + 5)
        started
      end

      it "stays pending past the window while the worker is there" do
        entry = add
        started = fire_and_ask(entry)
        waited = tick(started + (2 * six_hours))
        expect(waited).to have_attributes(status: "pending", detail: "turn is waiting for an answer")
        expect(stored(entry)).to have_attributes(failures: 0, enabled: true, pending_turn_id: "turn",
                                                 last_result: "turn is waiting for an answer",
                                                 waiting_seen_at: (started + (2 * six_hours)).utc.iso8601)
      end

      [["a repeating schedule", -> { every("1d") }, true], ["a one-off", -> { one_off }, false]].each do |name, recurrence, on|
        it "gives the turn a new window after the answer, and #{name} ends as fired" do
          entry = add(instance_exec(&recurrence))
          started = fire_and_ask(entry)
          tick(started + 25_200)
          answered

          running = tick(started + 25_500)
          expect(running).to have_attributes(status: "pending", detail: "waiting for turn turn")
          expect(stored(entry)).to have_attributes(failures: 0, last_result: "waiting for turn turn")

          turn_ended("completed", at: started + 25_600)
          expect(tick(started + 25_800).status).to eq("fired")
          expect(stored(entry)).to have_attributes(enabled: on, failures: 0, pending_turn_id: nil, waiting_seen_at: nil,
                                                   last_result: "turn completed")
        end
      end

      it "fails one window after it was last seen waiting when nothing more happens" do
        entry = add(every("1d"))
        started = fire_and_ask(entry)
        seen = started + 25_200
        tick(seen)
        answered

        expect(tick(seen + six_hours - 1).status).to eq("pending")
        expect(tick(seen + six_hours)).to have_attributes(status: "failed", detail: "no outcome")
        expect(stored(entry)).to have_attributes(failures: 1, enabled: true, waiting_seen_at: nil)
      end

      it "ignores a waiting_seen_at that is no time" do
        entry = add
        started = fire_and_ask(entry)
        worker_gone
        data = JSON.parse(File.read(schedules.path))
        data["schedules"].first["waiting_seen_at"] = "not-a-time"
        File.write(schedules.path, JSON.generate(data))
        expect(tick(started + described_class::PENDING_MIN_SECONDS - 1).status).to eq("pending")
        expect(tick(started + described_class::PENDING_MIN_SECONDS)).to have_attributes(status: "failed", detail: "no outcome")
      end

      it "counts one failure for a turn a restart cut, and a one-off is finished" do
        [[every("1m"), true], [one_off, false]].each do |recurrence, on|
          entry = add(recurrence)
          started = fire_and_ask(entry)
          tick(started + 300)
          answered
          turn_ended("canceled", at: started + 400, cancel_reason: "worker_stopped")
          expect(tick(started + 600)).to have_attributes(status: "failed", detail: "turn canceled: worker_stopped")
          expect(stored(entry)).to have_attributes(failures: 1, enabled: on, waiting_seen_at: nil)

          schedules.cancel(entry.id)
          worker_gone
          update_session { |saved| saved.last_turn = nil }
        end
      end

      # A leaving worker takes no answer any more, a starting one drops what
      # the one before it saved; a newer chi's still runs its turn, and its
      # own chi web or terminal answers it.
      { "leaving" => "failed", "starting" => "failed", "of a newer chi" => "pending" }.each do |state, status|
        it "is #{status} past the window with a worker that is #{state}" do
          entry = add
          started = fire_and_ask(entry)
          case state
          when "leaving" then @lock.mark_leaving(wait: 60)
          when "starting" then File.delete(File.join(session_dir, Samagotchi::WorkerSidecar::FILE))
          else
            Samagotchi::WorkerSidecar.new(port: 9, session_id: id, pid: Process.pid, protocol: Samagotchi::WorkerLink::PROTOCOL + 1)
                                     .write(session_dir)
          end
          expect(tick(started + six_hours).status).to eq(status)
        end
      end

      it "doesn't wait for a question that is cancelled" do
        entry = add
        started = fire_and_ask(entry)
        ask(at: started + 5, status: "cancelled")
        expect(tick(started + six_hours)).to have_attributes(status: "failed", detail: "no outcome")
      end

      it "reports a settled turn whose end and an open question have the same time" do
        entry = add
        started = fire_and_ask(entry)
        turn_ended("completed", at: started + 5)
        expect(tick(started + 300).status).to eq("fired")
      end

      # A command's card (/btw's, say) can open beside the turn and outlive it.
      [["failed", { error_kind: "auth", error_host: "main" }, "failed", false],
       ["completed", {}, "fired", true]].each do |outcome, facts, status, on|
        it "reports a turn that #{outcome} at once, though another question opened during it still waits" do
          entry = add
          started = fire_and_ask(entry)
          expect(tick(started + 300).status).to eq("pending")
          worker({})
          turn_ended(outcome, at: started + 400, **facts)

          expect(tick(started + 600).status).to eq(status)
          expect(stored(entry)).to have_attributes(pending_turn_id: nil, enabled: on)
        end
      end

      it "ends a turn that reached the step limit as fired: its question holds only the next firing" do
        entry = add
        started = due(entry)
        tick(started)
        worker({ awaiting_continue: true })
        turn_ended("completed", at: started + 5, exhausted: true, limit: 25)
        ask(at: started + 5.02, kind: "continue")

        expect(tick(started + 30)).to have_attributes(status: "fired", detail: "turn completed")
        expect(tick(started + 300)).to have_attributes(status: "skipped", detail: step_limit_words, code: code)
        expect(stored(entry)).to have_attributes(skips: 0, failures: 0, enabled: true)
      end
    end
  end

  # A message its crashed worker kept (WorkerInbound#take_input). Real workers:
  # worker_crash_e2e_spec.
  describe "a message that waits in a session with no worker" do
    let(:root) { Dir.mktmpdir("schedules-waiting") }
    let(:dir) { File.join(root, "sessions") }
    let(:anchor) { session(dir, status: "error").id }
    let(:input) { File.join(Samagotchi::Session.session_dir(anchor, state_dir: dir), "input") }
    let(:schedules) { store(dir, now: Time.now - 3600) }
    let(:started) { [described_class::BusyPart::STARTED_WORDS, "started_for_waiting"] }
    let(:plain) { ["a prompt is queued for it", nil] }
    let(:starts) { [] }

    before do
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox) { |id, event:, **| (starts << [id, event]) && :woken }
      Samagotchi::SessionInbox.write_input(File.dirname(input), prompt: "kept")
    end

    after { FileUtils.rm_rf(root) }

    def add(mode = "same", **) = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), mode: mode, **)

    # A skip's words and code, as its row keeps them.
    def tick
      schedules.tick(now: Time.now)
      schedules.entries(include_disabled: true).first.history.last.then { |row| [row[:detail], row[:code]] }
    end

    %w[same chain].each do |mode|
      it "starts it and skips once in #{mode} mode, and says so" do
        entry = add(mode)
        expect(tick).to eq(started)
        expect(starts).to eq([[anchor, :schedule_woke_session]])
        expect(schedules.lookup(entry.id)).to have_attributes(skips: 1, last_result: "skipped", enabled: true)
      end
    end

    it "starts it again only when that worker took something, or the owner enabled the schedule again" do
      entry = add
      File.utime(Time.now - 60, Time.now - 60, input)
      expect([tick, tick, starts.size]).to eq([started, plain, 1])

      File.utime(Time.now + 60, Time.now + 60, input)
      expect([tick, starts.size]).to eq([started, 2])

      File.utime(Time.now - 60, Time.now - 60, input)
      expect(tick).to eq(plain)
      schedules.disable(entry.id)
      schedules.enable(entry.id)
      expect([tick, starts.size]).to eq([started, 3])
    end

    it "starts nothing on a dry run, for one a worker holds behind a Continue offer, or in a stopped session" do
      add
      expect(schedules.tick(dry_run: true, now: Time.now).outcomes.first.detail).to eq("a prompt is queued for it")

      lock = Samagotchi::OwnerLock.acquire(File.dirname(input), kind: "worker")
      Samagotchi::WorkerSidecar.new(port: 9, session_id: anchor, pid: Process.pid, features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE])
                               .write(File.dirname(input))
      client = instance_double(Samagotchi::BridgeClient, get: [200, { input_pending: false, awaiting_continue: true }])
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(client)
      expect(tick).to eq(["its step-limit question waits for an answer", nil])
      lock.release

      Samagotchi::Session.mark_stopped(anchor, state_dir: dir)
      expect(tick.last).to eq("stopped")
      expect(starts).to be_empty
    end

    it "keeps the plain words when the start fails, and run-now starts it too" do
      entry = add
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_raise(Errno::ENOSPC)
      expect(tick).to eq(plain)

      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_return(:woken)
      expect(schedules.run_now(entry.id)).to have_attributes(status: "skipped", detail: started.first, code: started.last)
    end
  end

  it "queues a turn in same mode even when a tab is open on the worker" do
    Dir.mktmpdir("schedules-live-same") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      session_dir = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      Samagotchi::WorkerSidecar.new(port: 9, session_id: anchor, pid: Process.pid,
                                    features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE]).write(session_dir)
      lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, { open_streams: 2 }]))
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |_id, prompt:, **_kwargs|
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "scheduled-turn" })
      end

      schedules = store(dir)
      schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: described_class::SAME)
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect([outcome.status, outcome.detail]).to eq(["pending", "queued a turn"])
      lock.release
    end
  end

  it "skips when the live worker does not answer at all" do
    Dir.mktmpdir("schedules-live-dead") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      session_dir = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      Samagotchi::WorkerSidecar.new(port: 9, session_id: anchor, pid: Process.pid,
                                    features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE]).write(session_dir)
      lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [nil, nil]))

      schedules = store(dir)
      schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect([outcome.status, outcome.detail]).to eq(["skipped", "its worker is not answering"])
      lock.release
    end
  end

  it "skips a chain firing whose live worker has no /activity route" do
    Dir.mktmpdir("schedules-old-worker") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      session_dir = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      Samagotchi::WorkerSidecar.new(port: 9, session_id: anchor, pid: Process.pid, features: ["restart"]).write(session_dir)

      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect(outcome.status).to eq("skipped")
      expect(outcome.detail).to include("too old to ask")
      expect(schedules.lookup(entry.id).skips).to eq(1)
      lock.release
    end
  end

  it "answers a tick that finds the lock held with nothing due" do
    Dir.mktmpdir("schedules-locked-tick") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      held = File.open(schedules.lock_path, File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose, closed at the end
      held.flock(File::LOCK_EX)
      tick = schedules.tick(now: Time.now + 120)
      expect([tick.locked, tick.outcomes]).to eq([true, []])
      held.flock(File::LOCK_UN)
      held.close
      expect(schedules.lookup(entry.id).skips).to eq(0)
    end
  end

  it "records a failure when the firing itself blows up, and puts the clock back" do
    Dir.mktmpdir("schedules-firing") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_raise(Errno::ENOSPC)
      allow(Samagotchi::Log).to receive(:warn)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 1)
      outcome = schedules.tick(now: Time.now + 120).outcomes.first
      expect(outcome.status).to eq("failed")
      expect(outcome.disabled).to be(true)
      expect(outcome.detail).to include("Errno::ENOSPC")
      after = schedules.lookup(entry.id)
      expect(after.firing_since).to be_nil
      expect(after.failures).to eq(1)
      expect(after.enabled).to be(false)
      # The occurrence this tick tried comes back: it failed, it was not late.
      expect(Time.iso8601(after.next_due)).to eq(Time.iso8601(after.due_was))
      expect(Time.iso8601(after.next_due)).to eq(Time.iso8601(entry.next_due))
    end
  end

  it "marks an interrupted firing disabled when it reaches max_failures" do
    Dir.mktmpdir("schedules-interrupted-disabled") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), max_failures: 1)
      now = Time.iso8601(entry.next_due) + 1
      allow(Samagotchi::SessionContinue).to receive(:run).and_raise(Interrupt)

      expect { schedules.tick(now: now) }.to raise_error(Interrupt)

      outcome = schedules.tick(now: now + described_class::FIRING_TIMEOUT).outcomes.first
      expect(outcome).to have_attributes(status: "failed", detail: "interrupted", disabled: true)
      expect(outcome.entry).to have_attributes(failures: 1, enabled: false)
    end
  end

  it "marks an entry firing before the action, then records an interrupted firing without replaying it" do
    [
      ["every", every("1m")],
      ["weekday", described_class.recurrence(weekday: 1, time: "09:00")],
      ["date", described_class.recurrence(date: "2026-01-01T09:00")]
    ].each do |kind, recurrence|
      Dir.mktmpdir("schedules-killed") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Audit", recurrence: recurrence)
        now = Time.iso8601(entry.next_due) + 60
        # Interrupt is not a StandardError: `fire` does not rescue it, so the
        # tick dies between the advance and the action.
        allow(Samagotchi::SessionContinue).to receive(:run).and_raise(Interrupt)

        expect { schedules.tick(now: now) }.to raise_error(Interrupt)

        after = schedules.lookup(entry.id)
        expect(after.firing_since).to match(/\d{4}-\d{2}-\d{2}T/)
        expect(after.due_was).to eq(entry.next_due)
        expect(schedules.entries).to be_empty if kind == "date" # a one-off is spent
        # The tick that died already moved the clock: a tick at the same
        # instant finds nothing due, and nothing was archived.
        expect(schedules.tick(now: now).outcomes).to be_empty
        expect(archived?(dir, anchor)).to be(false)

        outcome = schedules.tick(now: now + described_class::FIRING_TIMEOUT).outcomes.first
        expect([outcome.status, outcome.detail]).to eq(%w[failed interrupted])
        after = schedules.lookup(entry.id)
        expect([after.firing_since, after.failures, after.last_result]).to eq([nil, 1, "interrupted"])
        expect(after.enabled).to eq(kind != "date")
        expect(schedules.entries).to be_empty if kind == "date"
      end
    end
  end

  it "drops a firing result that arrives after the reaper has recorded the interruption" do
    Dir.mktmpdir("schedules-stale-record") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      now = Time.utc(2026, 11, 10, 12)
      schedules = store(dir, now: now)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      due = Time.iso8601(entry.next_due) + 1
      started = Queue.new
      release = Queue.new
      allow(schedules).to receive(:fire) do |reserved, _index|
        started << true
        release.pop
        described_class::Outcome.new(id: reserved.id, title: reserved.title, status: "failed",
                                     detail: "late result", entry: reserved)
      end
      allow(Samagotchi::Log).to receive(:warn).and_call_original

      firing = Thread.new { schedules.tick(now: due) }
      started.pop
      reaped = schedules.tick(now: due + described_class::FIRING_TIMEOUT).outcomes.first
      release << true
      firing.value

      expect(reaped).to have_attributes(status: "failed", detail: "interrupted")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, last_result: "interrupted")
      expect(Samagotchi::Log).to have_received(:warn).with(
        :worker, "schedule_record_stale", hash_including(id: entry.id)
      )
    ensure
      release << true if firing&.alive?
      firing&.join
    end
  end

  it "keeps the occurrence when the firing is refused, and fires it at the next tick" do
    Dir.mktmpdir("schedules-race-skip") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      child = session(dir, parent: anchor, delegate: true, status: Samagotchi::Session::STATUS_RUNNING)
      # A terminal owns the running delegate: the continue of the anchor
      # refuses it (open_children) rather than move it under a new link.
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(child.id, state_dir: dir), kind: "tui")
      monday = Time.local(2026, 11, 9, 9, 0)
      schedules = store(dir, now: monday - 60)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: described_class.recurrence(weekday: 1, time: "09:00"))
      expect(Time.iso8601(entry.next_due)).to eq(monday)

      outcome = schedules.tick(now: monday).outcomes.first
      expect(outcome.status).to eq("skipped")
      expect(outcome.detail).to include(child.id[0, 8])

      after = schedules.lookup(entry.id)
      expect([after.skips, after.enabled, Time.iso8601(after.next_due)]).to eq([1, true, monday])

      # The terminal on the delegate goes; the next tick fires the Monday run
      # the skipped one tried.
      lock.release
      fired = schedules.tick(now: monday + 120).outcomes.first
      expect(fired.status).to eq("pending")
      expect(Time.iso8601(schedules.lookup(entry.id).next_due)).to eq(Time.local(2026, 11, 16, 9, 0))
    end
  end

  # Lifecycle C phase 3: a chain firing's continue that meets another
  # holding the chain end's transition lock past its wait (each of its
  # tries) is a skip, the occurrence kept; the firing limit covers the waits.
  it "skips a chain firing whose continue finds the transition lock held, and fires at the next tick" do
    Dir.mktmpdir("schedules-transition-busy") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"))
      allow(Samagotchi::SessionContinue).to receive(:run).and_wrap_original do |original, *args, **opts|
        original.call(*args, **opts, lock_wait: 0.02)
      end
      lock_dir = Samagotchi::Session.session_dir(anchor, state_dir: dir)
      FileUtils.mkdir_p(lock_dir)
      held = File.open(File.join(lock_dir, Samagotchi::SessionTransition::LOCK), File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose, closed below
      held.flock(File::LOCK_EX)

      outcome = schedules.tick(now: Time.now + 120).outcomes.first

      expect(outcome).to have_attributes(status: "skipped",
                                         detail: "session #{anchor[0, 8]} is busy with another change; try again in a moment")
      after = schedules.lookup(entry.id)
      expect([after.skips, after.failures, after.enabled]).to eq([1, 0, true])
      expect(Samagotchi::Session.list(state_dir: dir, include_archived: true).map(&:id)).to eq([anchor])
      expect(Samagotchi::ArchiveStore.archived?(lock_dir)).to be(false)

      held.close
      expect(schedules.tick(now: Time.now + 240).outcomes.first.status).to eq("pending")
    ensure
      held&.close
    end
  end

  it "gives a chain firing time for the recap, the transition lock on each try and the archive before it is interrupted" do
    continue = Samagotchi::SessionContinue
    expect(described_class::FIRING_TIMEOUT).to be > continue::RECAP_WAIT + (continue::TRIES * continue::LOCK_WAIT) + 5
  end

  it "keeps an accepted schedule turn pending until that turn completes" do
    Dir.mktmpdir("schedules-pending-success") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1

      started = schedules.tick(now: started_at).outcomes.first
      expect(started).to have_attributes(status: "pending", detail: "queued a turn")
      expect(schedules.lookup(entry.id)).to have_attributes(
        pending_session_id: anchor, pending_turn_id: turn_id, failures: 0, skips: 0
      )

      saved = Samagotchi::Session.load(anchor, state_dir: dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (started_at + 1).iso8601,
                                                 origin: "schedule", enqueued_id: turn_id)
      saved.save(state_dir: dir)
      resolved = schedules.tick(now: started_at + 2).outcomes.first

      expect(resolved).to have_attributes(status: "fired", detail: "turn completed")
      expect(schedules.lookup(entry.id)).to have_attributes(
        pending_session_id: nil, pending_turn_id: nil, failures: 0, skips: 0, last_result: "turn completed"
      )
    end
  end

  it "counts failed and canceled schedule turns as failures with their reasons" do
    %w[failed canceled].each do |turn_outcome|
      Dir.mktmpdir("schedules-pending-#{turn_outcome}") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1d"), mode: "same")
        turn_id = "scheduled-turn"
        deliveries = 0
        allow(Samagotchi::SessionManager).to receive(:deliver_turn) do
          deliveries += 1
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                        ack: { "enqueued_id" => turn_id })
        end
        started_at = Time.iso8601(entry.next_due) + 1
        expect(schedules.tick(now: started_at).outcomes.first.status).to eq("pending")

        saved = Samagotchi::Session.load(anchor, state_dir: dir)
        saved.last_turn = Samagotchi::LastTurn.new(outcome: turn_outcome, ended_at: (started_at + 1).iso8601,
                                                   enqueued_id: turn_id,
                                                   error_kind: (turn_outcome == "failed" ? "server" : nil),
                                                   cancel_reason: (turn_outcome == "canceled" ? "user" : nil))
        saved.save(state_dir: dir)
        resolved = schedules.tick(now: started_at + 2).outcomes.first

        expect(resolved).to have_attributes(status: "failed")
        expect(resolved.detail).to include(turn_outcome)
        expect(resolved.detail).to include(turn_outcome == "failed" ? "server" : "user")
        expect(schedules.lookup(entry.id)).to have_attributes(
          pending_session_id: nil, pending_turn_id: nil, failures: 1,
          next_due: (started_at + 86_400).iso8601
        )
        expect(schedules.tick(now: started_at + 3).outcomes).to be_empty
        expect(deliveries).to eq(1)
      end
    end
  end

  # Build 2: a turn failed for its configuration (the host doesn't serve the
  # session's model, or refused the key) fails every firing the same way:
  # the schedule turns off at its first such failure, its words naming the
  # model, the host and the fix; a flaky failure keeps the budget.
  it "turns a schedule off at its first model-not-served or auth failure, naming model, host and fix" do
    { "model_not_served" => { error_kind: "bad_request", error_reason: "model_not_served" },
      "auth" => { error_kind: "auth" },
      "server" => { error_kind: "server", retryable: true } }.each do |code, facts|
      Dir.mktmpdir("schedules-config-#{code}") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1d"), mode: "same", title: "check")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn)
          .and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => "t1" }))
        started_at = Time.iso8601(entry.next_due) + 1
        expect(schedules.tick(now: started_at).outcomes.first.status).to eq("pending")
        saved = Samagotchi::Session.load(anchor, state_dir: dir)
        saved.last_turn = Samagotchi::LastTurn.new(outcome: "failed", ended_at: (started_at + 1).iso8601, enqueued_id: "t1",
                                                   error_host: "main", **facts)
        saved.save(state_dir: dir)

        resolved = schedules.tick(now: started_at + 2).outcomes.first
        stored = schedules.lookup(entry.id)
        row = stored.history.last

        expect([resolved.status, resolved.code, row[:code], stored.failures]).to eq(["failed", code, code, 1]), code
        if code == "server"
          expect([stored.enabled, resolved.disabled, stored.disabled_notice, resolved.detail]).to eq([true, false, nil, "turn failed: server"])
          next
        end

        fix = code == "auth" ? "host main refused the key for main:m: fix the key, then enable" : "host main doesn't serve main:m: /model main:served or edit the session's model"
        expect([stored.enabled, resolved.disabled, resolved.detail, row[:detail]]).to eq([false, true, fix, "disabled: #{fix}"]), code
        expect(stored.disabled_notice).to include(kind: "failed", count: 1, reason: fix)
        expect(Samagotchi::ScheduleDisplay.off_reason(stored)).to eq("failures")
      end
    end
  end

  # Audit r25's edge, the fire path's own: a chain continue whose model
  # check can't resolve a model for the new link — the session's model's
  # host is gone from config.yml and no default is configured
  # (ModelProfile::MissingModel). No retry fixes it: a recurring entry turns
  # off at its first failure (HistoryPart::CONFIG_FAILURES), its words naming
  # the session's model and the fix, a code beside the words.
  it "turns a chain schedule off at its first firing the profile can't resolve a model for" do
    Dir.mktmpdir("schedules-model-missing") do |root|
      dir = File.join(root, "sessions")
      allow(Process).to receive(:spawn).and_return(12_345)
      # A host-qualified model whose host config.yml doesn't have, and no
      # default to fall back to: the continue's model check raises.
      anchor = session(dir, model: "openai:gpt-4o").id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Audit", recurrence: every("1m"), title: "audit")
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("default.model").and_return(nil)

      resolved = schedules.tick(now: Time.now + 120).outcomes.first
      stored = schedules.lookup(entry.id)
      row = stored.history.last

      expect(resolved).to have_attributes(status: "failed", code: Samagotchi::Schedules::HistoryPart::MODEL_MISSING)
      fix = "the session's model openai:gpt-4o can't be resolved: /model <id> or edit the session's model"
      expect(resolved.detail).to start_with(fix)
      expect([stored.failures, stored.enabled]).to eq([1, false])
      expect(row).to include(status: "failed", code: Samagotchi::Schedules::HistoryPart::MODEL_MISSING)
      # The row's words: the fix line first (it survives the DETAIL_MAX
      # clip), the exception's own after it.
      expect(row[:detail]).to start_with("disabled: #{fix}")
      expect(stored.disabled_notice).to include(kind: "failed", count: 1, reason: resolved.detail)
      expect(Samagotchi::ScheduleDisplay.off_reason(stored)).to eq("failures")
      # No retry: the entry is off, the next tick leaves it alone.
      expect(schedules.tick(now: Time.now + 180).outcomes).to be_empty
    end
  end

  it "does not re-enable or replay a date schedule when its accepted turn fails" do
    Dir.mktmpdir("schedules-pending-date-failure") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: described_class.recurrence(date: "2099-01-01T12:00"),
                            mode: "same")
      deliveries = 0
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do
        deliveries += 1
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => "scheduled-turn" })
      end
      started_at = Time.iso8601(entry.next_due) + 1
      expect(schedules.tick(now: started_at).outcomes.first.status).to eq("pending")

      saved = Samagotchi::Session.load(anchor, state_dir: dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "failed", ended_at: (started_at + 1).iso8601,
                                                 enqueued_id: "scheduled-turn")
      saved.save(state_dir: dir)
      expect(schedules.tick(now: started_at + 2).outcomes.first.status).to eq("failed")

      expect(schedules.lookup(entry.id)).to have_attributes(
        enabled: false, next_due: nil, failures: 1, pending_turn_id: nil
      )
      expect(schedules.tick(now: started_at + 3).outcomes).to be_empty
      expect(deliveries).to eq(1)
    end
  end

  it "resolves a pending turn from its own reply after a newer turn has run" do
    Dir.mktmpdir("schedules-pending-own-turn") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1
      schedules.tick(now: started_at)
      Samagotchi::SessionInbox.write_output(
        Samagotchi::Session.session_dir(anchor, state_dir: dir), "done", enqueued_id: turn_id
      )

      saved = Samagotchi::Session.load(anchor, state_dir: dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (started_at + 2).iso8601,
                                                 enqueued_id: "later-turn")
      saved.save(state_dir: dir)

      resolved = schedules.tick(now: started_at + 3).outcomes.first

      expect(resolved).to have_attributes(status: "fired", detail: "turn completed")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 0, pending_turn_id: nil)
    end
  end

  it "resolves its own completed turn before a later turn's pending question" do
    Dir.mktmpdir("schedules-pending-later-question") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1
      schedules.tick(now: started_at)
      Samagotchi::SessionInbox.write_output(
        Samagotchi::Session.session_dir(anchor, state_dir: dir), "done", enqueued_id: turn_id
      )

      saved = Samagotchi::Session.load(anchor, state_dir: dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (started_at + 2).iso8601,
                                                 enqueued_id: "later-turn")
      saved.pending_question = Samagotchi::PendingQuestion.new(id: "question", kind: "approval",
                                                               created_at: (started_at + 3).iso8601)
      saved.save(state_dir: dir)

      resolved = schedules.tick(now: started_at + 4).outcomes.first

      expect(resolved).to have_attributes(status: "fired", detail: "turn completed")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 0, pending_turn_id: nil)
    end
  end

  it "fails a pending firing when its session is gone" do
    Dir.mktmpdir("schedules-pending-session-gone") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1
      schedules.tick(now: started_at)
      File.delete(File.join(dir, "#{anchor}.json"))

      resolved = schedules.tick(now: started_at + 1).outcomes.first

      expect(resolved).to have_attributes(status: "failed", detail: "session gone")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, pending_turn_id: nil)
    end
  end

  # One schedule's damaged session file is that schedule's failure: the tick
  # goes on with the others, now and at every tick after.
  describe "a pending firing whose session file is damaged" do
    # What damages a file: cut in half, or JSON without a required field.
    {
      "cut in half" => ->(json) { json[0, json.size / 2] },
      "without its id" => ->(json) { JSON.generate(JSON.parse(json).except("id")) }
    }.each do |how, damage|
      it "fails alone, #{how}, and the other schedules fire at this tick and the next" do
        Dir.mktmpdir("schedules-pending-damaged") do |root|
          dir = File.join(root, "sessions")
          damaged = session(dir).id
          other = session(dir).id
          schedules = store(dir)
          delivered = []
          allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |target, **|
            delivered << target
            Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                          ack: { "enqueued_id" => "turn-#{delivered.size}" })
          end
          entry = schedules.add(target: damaged, prompt: "Check", recurrence: every("1h"), mode: "same")
          started_at = Time.iso8601(entry.next_due) + 1
          schedules.tick(now: started_at)
          healthy = schedules.add(target: other, prompt: "Other", recurrence: every("1m"), mode: "same")
          file = File.join(dir, "#{damaged}.json")
          good = File.read(file)
          File.write(file, damage.call(good))

          first = schedules.tick(now: started_at + 60).outcomes.to_h { |outcome| [outcome.id, outcome] }
          expect(first[entry.id]).to have_attributes(status: "failed", detail: "session file damaged")
          expect(first[healthy.id]).to have_attributes(status: "pending", detail: "queued a turn")
          expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, pending_turn_id: nil, enabled: true,
                                                                last_result: "session file damaged")
          second = schedules.tick(now: started_at + 61).outcomes
          expect(second.map { |outcome| [outcome.id, outcome.status] }).to eq([[healthy.id, "pending"]])

          # The file good again: the firing that failed is not started a
          # second time, the schedule goes on at its next occurrence.
          File.write(file, good)
          schedules.tick(now: started_at + 120)
          expect(delivered.count(damaged)).to eq(1)
          schedules.tick(now: started_at + 3700)
          expect(delivered.count(damaged)).to eq(2)
        end
      end
    end
  end

  it "fails a pending turn with no known outcome after its bounded hard limit" do
    Dir.mktmpdir("schedules-pending-hard-limit") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1
      schedules.tick(now: started_at)
      limit = started_at + described_class::PENDING_MIN_SECONDS

      expect(schedules.tick(now: limit - 1).outcomes.first.status).to eq("pending")
      resolved = schedules.tick(now: limit).outcomes.first

      expect(resolved).to have_attributes(status: "failed", detail: "no outcome")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, pending_turn_id: nil)
    end
  end

  it "expires a stale pending turn id left by an older ticker" do
    Dir.mktmpdir("schedules-stale-pending-id") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      now = Time.utc(2026, 11, 10, 12)
      schedules = store(dir, now: now)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
      data = JSON.parse(File.read(schedules.path))
      data.fetch("schedules").first.merge!(
        "firing_since" => (now - described_class::PENDING_MIN_SECONDS - 1).iso8601,
        "pending_session_id" => anchor,
        "pending_turn_id" => "stale-ticker-turn"
      )
      File.write(schedules.path, JSON.generate(data))

      outcome = schedules.tick(now: now).outcomes.first

      expect(outcome).to have_attributes(status: "failed", detail: "no outcome")
      expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, pending_turn_id: nil)
    end
  end

  it "expires pending turns with a missing or invalid firing timestamp" do
    [nil, "not-a-time"].each do |firing_since|
      Dir.mktmpdir("schedules-pending-missing-firing-time") do |root|
        dir = File.join(root, "sessions")
        anchor = session(dir).id
        now = Time.utc(2026, 11, 10, 12)
        schedules = store(dir, now: now)
        entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1m"), mode: "same")
        data = JSON.parse(File.read(schedules.path))
        data.fetch("schedules").first.merge!(
          "firing_since" => firing_since,
          "pending_session_id" => anchor,
          "pending_turn_id" => "stale-ticker-turn"
        )
        File.write(schedules.path, JSON.generate(data))

        outcome = schedules.tick(now: now).outcomes.first

        expect(outcome).to have_attributes(status: "failed", detail: "no outcome")
        expect(schedules.lookup(entry.id)).to have_attributes(failures: 1, pending_turn_id: nil)
      end
    end
  end

  it "fails a turn whose question nobody holds any more (no live worker) at its hard limit" do
    Dir.mktmpdir("schedules-pending-question") do |root|
      dir = File.join(root, "sessions")
      anchor = session(dir).id
      schedules = store(dir)
      entry = schedules.add(target: anchor, prompt: "Check", recurrence: every("1d"), mode: "same")
      turn_id = "scheduled-turn"
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file,
                                                      ack: { "enqueued_id" => turn_id })
      )
      started_at = Time.iso8601(entry.next_due) + 1
      expect(schedules.tick(now: started_at).outcomes.first.status).to eq("pending")

      saved = Samagotchi::Session.load(anchor, state_dir: dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (started_at + 1).iso8601,
                                                 enqueued_id: turn_id)
      saved.pending_question = Samagotchi::PendingQuestion.new(id: "question", kind: "approval",
                                                               created_at: started_at.iso8601)
      saved.save(state_dir: dir)

      waiting = schedules.tick(now: started_at + described_class::FIRING_TIMEOUT + 1).outcomes.first
      expect(waiting).to have_attributes(status: "pending", detail: "turn is waiting for an answer")

      limit = started_at + described_class::PENDING_MAX_SECONDS
      expect(schedules.tick(now: limit - 1).outcomes.first.status).to eq("pending")
      failed = schedules.tick(now: limit).outcomes.first
      expect(failed).to have_attributes(status: "failed", detail: "no outcome")
      expect(schedules.lookup(entry.id)).to have_attributes(
        failures: 1, pending_turn_id: nil, next_due: (started_at + 86_400).iso8601
      )
      expect(schedules.tick(now: limit + 1).outcomes).to be_empty
      expect(Samagotchi::SessionManager).to have_received(:deliver_turn).once
    end
  end

  # What the session hub shows on a session (Schedules.session_marks, the
  # cached marks; Schedules.shown_marks, the page's): every enabled
  # schedule by its resolved target, with its skips and its newest skip's
  # words, then the ones a session's page says.
  describe "the marks a session shows (.session_marks, .shown_marks)" do
    it "marks a schedule's target with no skip yet, the page showing it only while the session is stopped" do
      Dir.mktmpdir("schedules-marks-none") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        entry = store(dir).add(target: id, prompt: "Reflect", recurrence: every("1d"), title: "nightly reflect")

        marks = described_class.session_marks(state_dir: dir)
        expect(marks).to eq(id => [{ id: entry.id, title: "nightly reflect", skips: 0, max_skips: 12, reason: nil, open_tab: false,
                                     stopped_skip: false }])
        expect(described_class.shown_marks(marks[id], stopped: true))
          .to eq([{ id: entry.id, title: "nightly reflect", skips: 0, max_skips: 12, kind: "stopped", reason: nil }])
        expect(described_class.shown_marks(marks[id], stopped: false)).to eq([])
      end
    end

    it "marks a stopped session's skips, the page saying stopped in its own words" do
      Dir.mktmpdir("schedules-marks-stopped") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"))
        Samagotchi::Session.mark_stopped(id, state_dir: dir)
        schedules.tick(now: Time.now + 120)

        mark = described_class.session_marks(state_dir: dir).fetch(id)
        expect(mark).to eq([{ id: entry.id, title: nil, skips: 1, max_skips: 12,
                              reason: Samagotchi::Schedules::BusyPart::BUSY_WORDS[:stopped], open_tab: false, stopped_skip: true }])
        expect(described_class.shown_marks(mark, stopped: true))
          .to eq([{ id: entry.id, title: nil, skips: 1, max_skips: 12, kind: "stopped", reason: nil }])
        # Started again before the next firing: no line, the next tick runs it.
        expect(mark.first).to include(stopped_skip: true)
        expect(described_class.shown_marks(mark, stopped: false)).to eq([])
      end
    end

    # The page classifies a skip by its row's code; the words only for a
    # row an older chi wrote without one (N-1), so a reworded sentence with
    # a code still classifies.
    it "classifies a skip by its row's code, by its words only for a row without one" do
      Dir.mktmpdir("schedules-marks-codes") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1d"))
        kinds = {
          { "detail" => described_class::BusyPart::BUSY_WORDS[:stopped] } => [false, true],
          { "detail" => described_class::BusyPart::OPEN_TAB_WORDS } => [true, false],
          { "detail" => "the owner paused it (reworded)", "code" => "stopped" } => [false, true],
          { "detail" => "reworded", "code" => Samagotchi::SessionManager::DeliverResult::STOPPED["error"] } => [false, true],
          { "detail" => "a tab, reworded", "code" => "open_tab" } => [true, false],
          { "detail" => described_class::BusyPart::BUSY_WORDS[:stopped], "code" => "worker_busy" } => [false, false],
          { "detail" => "a turn is running in it" } => [false, false]
        }
        kinds.each do |row, (open_tab, stopped_skip)|
          data = JSON.parse(File.read(schedules.path))
          data["schedules"].first.merge!("skips" => 1,
                                         "history" => [row.merge("at" => Time.now.utc.iso8601, "status" => "skipped")])
          File.write(schedules.path, JSON.generate(data))

          mark = described_class.session_marks(state_dir: dir).fetch(id).first
          expect([mark[:id], mark[:open_tab], mark[:stopped_skip], mark[:reason]]).to eq([entry.id, open_tab, stopped_skip, row["detail"]]),
                                                                                      row.inspect
        end
      end
    end

    it "writes a skip's code beside its words: the busy cell's, open_tab's" do
      Dir.mktmpdir("schedules-marks-row-code") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"))
        Samagotchi::Session.mark_stopped(id, state_dir: dir)
        schedules.tick(now: Time.now + 120)

        row = schedules.lookup(entry.id).history.last
        expect(row).to include(status: "skipped", detail: described_class::BusyPart::BUSY_WORDS[:stopped], code: "stopped")
      end
    end

    # N1 (a): a one-turn run (`chi -p X --non-interactive`) on a session its
    # owner stopped. The tick skips every firing as stopped (F1, the stop
    # marker first) while the session's shown status is the run's, so the
    # stop is not over: the page names the schedule, as #stopped_target and
    # the tick read it.
    it "keeps a stopped skip's mark while a one-turn run holds a stopped session" do
      Dir.mktmpdir("schedules-marks-tui") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"))
        Samagotchi::Session.mark_stopped(id, state_dir: dir)
        lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(id, state_dir: dir), kind: "tui")
        schedules.tick(now: Time.now + 120)

        expect(schedules.lookup(entry.id).history.last).to include(status: "skipped", code: "stopped")
        expect(Samagotchi::SessionLifecycle.read(id, state_dir: dir).state).to eq(:tui_owned)
        expect(schedules.stopped?(id)).to be(true)
        expect(schedules.stopped_target(schedules.lookup(entry.id))).to eq(id)
        expect(schedules.waiting(id)).to have_attributes(stopped: true, entries: [have_attributes(id: entry.id)])
        mark = described_class.session_marks(state_dir: dir).fetch(id)
        expect(described_class.shown_marks(mark, stopped: schedules.stopped?(id)).map { |shown| shown[:kind] }).to eq(["stopped"])
        lock.release
      end
    end

    it "classifies a chain's skip for an open tab, from the newest skipped row" do
      Dir.mktmpdir("schedules-marks-open-tab") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        session_dir = Samagotchi::Session.session_dir(id, state_dir: dir)
        Samagotchi::WorkerSidecar.new(port: 9, session_id: id, pid: Process.pid,
                                      features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE]).write(session_dir)
        lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, { open_streams: 1 }]))
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"), title: "reflect")
        schedules.tick(now: Time.now + 120)
        # The newest row is the edit's, not the skip's.
        schedules.edit(entry.id, title: "nightly reflect")
        lock.release

        mark = described_class.session_marks(state_dir: dir).fetch(id)
        expect(mark.first).to include(skips: 1, open_tab: true, reason: described_class::BusyPart::OPEN_TAB_WORDS)
        expect(described_class.shown_marks(mark, stopped: false))
          .to eq([{ id: entry.id, title: "nightly reflect", skips: 1, max_skips: 12, kind: "open_tab", reason: nil }])
      end
    end

    it "shows another skip's words as recorded, and several schedules in due order" do
      later = { id: "b", title: nil, skips: 2, max_skips: 12, reason: "a turn is running in it", open_tab: false, stopped_skip: false }
      sooner = { id: "a", title: "t", skips: 0, max_skips: 12, reason: nil, open_tab: false, stopped_skip: false }

      expect(described_class.shown_marks([sooner, later], stopped: false))
        .to eq([{ id: "b", title: nil, skips: 2, max_skips: 12, kind: "other", reason: "a turn is running in it" }])
      expect(described_class.shown_marks([sooner, later], stopped: true).map { |m| m[:id] }).to eq(%w[a b])
      expect(described_class.shown_marks(nil, stopped: true)).to eq([])
    end

    # A firing in flight (a tick holds it, or its turn runs: pending) is
    # running: marked with no skips (they reset only when it settles), so the
    # page names it only while its session is stopped, as the Stop sheet
    # (#waiting_on) does.
    it "marks a schedule whose firing is in flight with no skips, shown only while the session is stopped" do
      Dir.mktmpdir("schedules-marks-firing") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1d"))
        data = JSON.parse(File.read(schedules.path))
        data["schedules"].first.merge!("skips" => 2, "pending_session_id" => id, "pending_turn_id" => "t1",
                                       "firing_since" => Time.now.utc.iso8601)
        File.write(schedules.path, JSON.generate(data))
        expect(schedules.lookup(entry.id).pending_session_id).to eq(id)

        marks = described_class.session_marks(state_dir: dir).fetch(id)
        expect(marks.first).to include(id: entry.id, skips: 0, reason: nil)
        expect(described_class.shown_marks(marks, stopped: false)).to eq([])
        expect(described_class.shown_marks(marks, stopped: true).map { |mark| mark[:kind] }).to eq(["stopped"])
        expect(schedules.waiting_on(id).map(&:id)).to eq([entry.id])

        data["schedules"].first.merge!("firing_since" => nil, "pending_session_id" => nil, "pending_turn_id" => nil)
        File.write(schedules.path, JSON.generate(data))
        expect(described_class.session_marks(state_dir: dir).fetch(id).first).to include(skips: 2)
      end
    end

    # Two skips (the worker says a turn is running), then a firing whose
    # turn fails ("turn failed: server"): the counters end at skips 2,
    # failures 1, the newest outcome row the failure. The worker's sidecar
    # and its lock stay for the spec's last tick; the helper hands the lock
    # back to release it.
    def skip_twice_then_fail(state_dir, schedules, target, started_at)
      session_dir = Samagotchi::Session.session_dir(target, state_dir: state_dir)
      Samagotchi::WorkerSidecar.new(port: 9, session_id: target, pid: Process.pid,
                                    features: [Samagotchi::WorkerLink::ACTIVITY_FEATURE]).write(session_dir)
      lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, { turn_running: true }]))

      expect(schedules.tick(now: started_at).outcomes.first.status).to eq("skipped")
      expect(schedules.tick(now: started_at).outcomes.first.status).to eq("skipped")

      turn_id = "scheduled-turn"
      allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, {}]))
      allow(Samagotchi::SessionManager).to receive(:deliver_turn) do
        Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :file, ack: { "enqueued_id" => turn_id })
      end
      expect(schedules.tick(now: started_at + 61).outcomes.first.status).to eq("pending")
      saved = Samagotchi::Session.load(target, state_dir: state_dir)
      saved.last_turn = Samagotchi::LastTurn.new(outcome: "failed", ended_at: (started_at + 62).iso8601,
                                                 enqueued_id: turn_id, error_kind: "server")
      saved.save(state_dir: state_dir)
      expect(schedules.tick(now: started_at + 63).outcomes.first.status).to eq("failed")
      lock
    end

    # The notice describes the newest outcome: a failure supersedes the
    # skips before it. The counters keep counting (max_skips needs them),
    # but the running session's page says nothing until a later skip.
    it "marks nothing after a failed firing, and marks again when a later skip comes" do
      Dir.mktmpdir("schedules-marks-fail") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"), mode: "same", title: "nightly reflect")
        started_at = Time.iso8601(entry.next_due) + 1
        lock = skip_twice_then_fail(dir, schedules, id, started_at)
        expect(schedules.lookup(entry.id)).to have_attributes(skips: 2, failures: 1)

        expect(described_class.shown_marks(described_class.session_marks(state_dir: dir).fetch(id), stopped: false)).to eq([])

        # A later skip speaks again, with the counter the failure left: 3 of 12.
        allow(Samagotchi::BridgeClient).to receive(:new).and_return(double("client", get: [200, { turn_running: true }]))
        expect(schedules.tick(now: started_at + 122).outcomes.first.status).to eq("skipped")
        expect(schedules.lookup(entry.id).skips).to eq(3)
        expect(described_class.shown_marks(described_class.session_marks(state_dir: dir).fetch(id), stopped: false))
          .to eq([{ id: entry.id, title: "nightly reflect", skips: 3, max_skips: 12, kind: "other", reason: "a turn is running in it" }])
        lock.release
      end
    end

    # The waits case stays: every mark shows while the session is stopped.
    # The newest outcome is the failure, so no skip count rides along: the
    # page's own sentence ("waits"), not "skipped 2 of 12".
    it "marks a stopped session even when its newest outcome is a failure" do
      Dir.mktmpdir("schedules-marks-fail-stopped") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: id, prompt: "Reflect", recurrence: every("1m"), mode: "same", title: "nightly reflect")
        started_at = Time.iso8601(entry.next_due) + 1
        lock = skip_twice_then_fail(dir, schedules, id, started_at)
        lock.release
        Samagotchi::Session.mark_stopped(id, state_dir: dir)

        expect(described_class.shown_marks(described_class.session_marks(state_dir: dir).fetch(id), stopped: true))
          .to eq([{ id: entry.id, title: "nightly reflect", skips: 0, max_skips: 12, kind: "stopped", reason: nil }])
      end
    end

    it "marks nothing for a disabled schedule, and reads no session list when none is enabled" do
      Dir.mktmpdir("schedules-marks-disabled") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        schedules.disable(schedules.add(target: id, prompt: "Off", recurrence: every("1h")).id)

        expect(Samagotchi::SessionChain::Links).not_to receive(:new)
        expect(described_class.session_marks(state_dir: dir)).to eq({})
      end
    end

    it "marks a same-mode session and a chain's end in due order" do
      Dir.mktmpdir("schedules-marks-order") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        later = schedules.add(target: id, prompt: "Later", recurrence: every("2h"), mode: described_class::SAME)
        sooner = schedules.add(target: id, prompt: "Sooner", recurrence: every("1h"))

        expect(described_class.session_marks(state_dir: dir).fetch(id).map { |m| m[:id] }).to eq([sooner.id, later.id])
      end
    end

    it "is empty, with no raise and no log line, for a schedules.json that isn't JSON" do
      Dir.mktmpdir("schedules-marks-corrupt") do |root|
        dir = File.join(root, "sessions")
        session(dir)
        FileUtils.mkdir_p(root)
        File.write(store(dir).path, "{ not json")
        expect(Samagotchi::Log).not_to receive(:warn)

        expect(described_class.session_marks(state_dir: dir)).to eq({})
      end
    end

    # chi web's hub hands its projection's rows in: the same marks, no listing.
    def chain_rows(dir)
      Dir.glob(File.join(dir, "*.json")).filter_map do |path|
        saved = Samagotchi::Session.summary_from_file(path)
        saved && Samagotchi::SessionChain::Links::Row.new(id: saved.id, continues: saved.continues,
                                                          archived: archived?(dir, saved.id), created_at: saved.created_at)
      end
    end

    it "marks the same over given rows as over the listing: an archived chain end, a gone head, a live chain" do
      Dir.mktmpdir("schedules-marks-rows") do |root|
        dir = File.join(root, "sessions")
        first = session(dir).id
        live_end = session(dir, continues: first).id
        ended = session(dir).id
        archived_end = session(dir, continues: ended).id
        headless = session(dir).id
        schedules = store(dir)
        schedules.add(target: first, prompt: "Live", recurrence: every("1h"))
        schedules.add(target: ended, prompt: "Archived end", recurrence: every("2h"))
        gone_head = schedules.add(target: headless, prompt: "Gone head", recurrence: every("3h"))
        schedules.send(:write_under_lock) do |file|
          position = file.entries.index { |candidate| candidate.is_a?(described_class::Entry) && candidate.id == gone_head.id }
          file.entries[position] = file.entries[position].with(head: SecureRandom.uuid)
        end
        [ended, archived_end].each { |id| Samagotchi::ArchiveStore.archive(id, state_dir: dir) }

        listed = described_class.session_marks(state_dir: dir)
        expect(listed.keys).to contain_exactly(live_end, headless)
        rows = chain_rows(dir)
        expect(Samagotchi::Session).not_to receive(:list)
        expect(described_class.session_marks(state_dir: dir, sessions: rows)).to eq(listed)
      end
    end

    it "is empty when the chain walk fails, one warn line and no raise" do
      Dir.mktmpdir("schedules-marks-walk") do |root|
        dir = File.join(root, "sessions")
        store(dir).add(target: session(dir).id, prompt: "Reflect", recurrence: every("1d"))
        allow(Samagotchi::SessionChain::Links).to receive(:new).and_raise(Errno::EACCES, "sessions")
        allow(Samagotchi::Log).to receive(:warn)

        expect(described_class.session_marks(state_dir: dir)).to eq({})
        expect(Samagotchi::Log).to have_received(:warn).with(:worker, "schedule_marks_unreadable", anything).once
      end
    end
  end

  # What a stop leaves waiting (#waiting_on, Schedules.waiting_on): the enabled
  # schedules whose resolved target (#target_of) is the stopped session.
  describe "the schedules a stop leaves waiting (#waiting_on)" do
    it "names the schedules on a chain's end, a hand-continued link included, not the archived link before it" do
      Dir.mktmpdir("schedules-waiting-chain") do |root|
        dir = File.join(root, "sessions")
        first = session(dir).id
        schedules = store(dir)
        entry = schedules.add(target: first, prompt: "Reflect", recurrence: every("1d"), title: "reflect")
        expect(schedules.waiting_on(first).map(&:id)).to eq([entry.id])

        Samagotchi::ArchiveStore.archive(first, state_dir: dir)
        continued = session(dir, continues: first).id

        expect(schedules.waiting_on(continued).map(&:id)).to eq([entry.id])
        expect(schedules.waiting_on(first)).to eq([])
      end
    end

    it "names a same-mode schedule's session, never a disabled one, and several in due order" do
      Dir.mktmpdir("schedules-waiting-same") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        later = schedules.add(target: id, prompt: "Later", recurrence: every("2h"), mode: described_class::SAME)
        sooner = schedules.add(target: id, prompt: "Sooner", recurrence: every("1h"))
        off = schedules.add(target: id, prompt: "Off", recurrence: every("30m"))
        schedules.disable(off.id)

        expect(schedules.waiting_on(id).map(&:id)).to eq([sooner.id, later.id])
        expect(schedules.waiting_on(session(dir).id)).to eq([])
      end
    end

    it "lists no session when no schedule is enabled" do
      Dir.mktmpdir("schedules-waiting-none") do |root|
        dir = File.join(root, "sessions")
        id = session(dir).id
        schedules = store(dir)
        schedules.disable(schedules.add(target: id, prompt: "Off", recurrence: every("1h")).id)

        expect(Samagotchi::SessionChain::Links).not_to receive(:new)
        expect(schedules.waiting_on(id)).to eq([])
      end
    end

    describe ".waiting_on (the stop's caller: never raises)" do
      it "answers each schedule's id and title" do
        Dir.mktmpdir("schedules-waiting-class") do |root|
          dir = File.join(root, "sessions")
          id = session(dir).id
          entry = store(dir).add(target: id, prompt: "Reflect", recurrence: every("1d"), title: "reflect samagotchi")
          untitled = store(dir).add(target: id, prompt: "Check", recurrence: every("2d"))

          expect(described_class.waiting_on(id, state_dir: dir))
            .to eq([{ id: entry.id, title: "reflect samagotchi" }, { id: untitled.id, title: nil }])
        end
      end

      it "is empty with no schedules.json, and quietly so" do
        Dir.mktmpdir("schedules-waiting-missing") do |root|
          dir = File.join(root, "sessions")
          id = session(dir).id
          expect(Samagotchi::Log).not_to receive(:warn)

          expect(described_class.waiting_on(id, state_dir: dir)).to eq([])
        end
      end

      # The lenient read, quiet: a Stop tap must not log the store's
      # complaint each time (the tick and chi schedule say it).
      it "is empty with a schedules.json that isn't JSON, no raise and no log line" do
        Dir.mktmpdir("schedules-waiting-corrupt") do |root|
          dir = File.join(root, "sessions")
          id = session(dir).id
          FileUtils.mkdir_p(root)
          File.write(store(dir).path, "{ not json")
          expect(Samagotchi::Log).not_to receive(:warn)

          expect(described_class.waiting_on(id, state_dir: dir)).to eq([])
        end
      end

      it "is empty when the chain walk fails, one warn line and no raise" do
        Dir.mktmpdir("schedules-waiting-walk") do |root|
          dir = File.join(root, "sessions")
          id = session(dir).id
          store(dir).add(target: id, prompt: "Reflect", recurrence: every("1d"))
          allow(Samagotchi::SessionChain::Links).to receive(:new).and_raise(Errno::EACCES, "sessions")
          allow(Samagotchi::Log).to receive(:warn)

          expect(described_class.waiting_on(id, state_dir: dir)).to eq([])
          expect(Samagotchi::Log).to have_received(:warn).with(:worker, "schedules_waiting_unreadable", hash_including(sid: id)).once
        end
      end
    end
  end
end
