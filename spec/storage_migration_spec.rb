# frozen_string_literal: true

require "digest"
require "json"
require "stringio"
require "tmpdir"
require "spec_helper"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/sessions_command"
require "samagotchi/storage_migration"
require "samagotchi/note_delivery"
require "samagotchi/worker_boot"

# `chi sessions migrate` (StorageMigration): saved sessions moved to the
# current storage format, here their messages beside <id>.json
# (session.split_messages), one session at a time under its locks, the
# ones someone holds left for their own next save.
RSpec.describe Samagotchi::StorageMigration do
  let(:tmp) { Dir.mktmpdir("storage-migration") }
  let(:state_dir) { Samagotchi::Session.default_state_dir }
  let(:log) { File.join(tmp, "chi.log") }
  let(:locks) { [] }

  around do |example|
    with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1", "XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
  end

  before { Samagotchi::Log.configure(path: log, level: :info) }

  after do
    locks.each(&:release)
    FileUtils.rm_rf(tmp)
  end

  def head = { role: "system", content: "You are chi." }
  def user(text) = { role: "user", content: text }

  # A session saved inline (the setting off), as chi 0.201.0 writes it.
  def inline_session(messages = [head, user("hi")])
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmp,
                                              messages: messages, test_run: false)
    with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") { session.save(state_dir: state_dir) }
    data = metadata(session.id)
    data["written_by"] = "0.201.0"
    File.write(path(session.id), "#{JSON.pretty_generate(data)}\n")
    session
  end

  def path(id) = Samagotchi::Session.session_file(id, state_dir: state_dir)
  def dir(id) = Samagotchi::Session.session_dir(id, state_dir: state_dir)
  def metadata(id) = JSON.parse(File.read(path(id)))
  def generations(id) = Dir.glob(File.join(dir(id), "messages-*.jsonl")).map { |file| File.basename(file) }
  def contents(id) = Samagotchi::Session.load(id, state_dir: state_dir).messages.map { |message| message[:content] }
  def run(**) = described_class.run(state_dir: state_dir, **)
  def step(report) = report.steps.fetch(0)

  def tree
    Dir.glob(File.join(state_dir, "**", "*"), File::FNM_DOTMATCH).sort.to_h do |file|
      [file, File.file?(file) ? Digest::SHA256.file(file).hexdigest : :dir]
    end
  end

  def shapes
    records = File.open(log) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.event == "save_shape" } }
    records.map(&:fields)
  end

  it "converts an inline session: its messages in a generation, every other key as it was, no save" do
    session = inline_session
    before = metadata(session.id)

    report = run
    after = metadata(session.id)

    expect(step(report)).to have_attributes(id: "session-split-messages", version: 1, converted: [session.id], done: 0,
                                            skipped: {}, failed: {})
    expect(after.except("messages_log")).to eq(before.except("messages"))
    expect(after.keys).to eq(before.keys.map { |key| key == "messages" ? "messages_log" : key })
    expect(after["messages_log"]).to include("v" => 1, "file" => generations(session.id).first, "count" => 2)
    expect(contents(session.id)).to eq(["You are chi.", "hi"])
    expect(step(report).bytes_after).to eq(File.size(path(session.id)))
    expect(step(report).bytes_before).to eq(JSON.pretty_generate(before).bytesize + 1)
  end

  it "has the messages in their file, synced to the disk, before <id>.json names it" do
    session = inline_session
    seen = nil
    order = []
    allow(Samagotchi::SessionMessages).to receive(:sync!).and_wrap_original do |original, io|
      order << [:sync, File.basename(io.path)]
      original.call(io)
    end
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content, **opts, &block|
      if file == path(session.id)
        seen = Dir.glob(File.join(dir(session.id), "messages-*.jsonl")).sum { |gen| File.size(gen) }
        order << [:write, File.basename(file)]
      end
      original.call(file, content, **opts, &block)
    end
    run
    expect(seen).to eq(metadata(session.id)["messages_log"]["bytes"])
    expect(order).to eq([[:sync, metadata(session.id)["messages_log"]["file"]], [:write, "#{session.id}.json"]])
  end

  it "falls back to fsync when macOS refuses the platform's full sync (F_FULLFSYNC)" do
    File.open(File.join(tmp, "synced"), "w") do |io|
      io.write("x")
      stub_const("RUBY_PLATFORM", "x86_64-darwin")
      allow(io).to receive(:fcntl).and_raise(Errno::EINVAL)
      allow(io).to receive(:fsync).and_call_original
      Samagotchi::SessionMessages.sync!(io)
      expect(io).to have_received(:fcntl).with(Samagotchi::SessionMessages::FULLFSYNC)
      expect(io).to have_received(:fsync)
    end
  end

  it "does not fall back when macOS full sync fails with an I/O error" do
    File.open(File.join(tmp, "synced"), "w") do |io|
      stub_const("RUBY_PLATFORM", "x86_64-darwin")
      allow(io).to receive(:fcntl).and_raise(Errno::EIO)
      allow(io).to receive(:fsync)

      expect { Samagotchi::SessionMessages.sync!(io) }.to raise_error(Errno::EIO)
      expect(io).not_to have_received(:fsync)
    end
  end

  it "propagates an I/O error from fsync after macOS full sync is refused" do
    File.open(File.join(tmp, "synced"), "w") do |io|
      stub_const("RUBY_PLATFORM", "x86_64-darwin")
      allow(io).to receive(:fcntl).and_raise(Errno::EINVAL)
      allow(io).to receive(:fsync).and_raise(Errno::EIO)

      expect { Samagotchi::SessionMessages.sync!(io) }.to raise_error(Errno::EIO)
    end
  end

  it "leaves a converted session to append on its next save (its lines are the ones a save writes)" do
    session = inline_session([head, user("hi"), { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "a" } }] },
                              { role: "tool_response", content: "ok", tool_call_id: "c1" }])
    run
    loaded = Samagotchi::Session.load(session.id, state_dir: state_dir)
    loaded.messages << user("next")
    loaded.save(state_dir: state_dir)

    expect(shapes.last).to include("shape" => "append", "by" => "append", "added" => "1")
  end

  it "writes nothing on a dry run, and makes no folder for a session that has none" do
    session = inline_session
    FileUtils.rm_rf(dir(session.id))
    before = tree

    report = run(dry_run: true)

    expect(tree).to eq(before)
    expect([step(report).pending, step(report).converted, step(report).bytes_after]).to eq([[session.id], [], nil])
    expect(step(report).bytes_before).to eq(File.size(path(session.id)))
  end

  it "counts a split session done, and converts nothing on a second run" do
    session = inline_session
    run
    before = tree

    report = run
    expect([step(report).converted, step(report).done]).to eq([[], 1])
    expect(tree).to eq(before)
    expect(contents(session.id)).to eq(["You are chi.", "hi"])
  end

  it "skips a session a worker owns, one being started, one a transition holds, and one that doesn't parse" do
    owned, starting, held, broken = Array.new(4) { inline_session }
    locks << Samagotchi::OwnerLock.acquire(dir(owned.id), kind: "worker")
    Samagotchi::StartingMarker.mark(starting.id, state_dir: state_dir)
    File.write(path(broken.id), "{not json")
    before = tree

    report = nil
    Samagotchi::SessionTransition.exclusive([held.id], kind: :continue, state_dir: state_dir) { report = run }

    expect(step(report).skipped).to eq("owned" => [owned.id], "starting" => [starting.id], "held" => [held.id],
                                       "unreadable" => [broken.id])
    expect(step(report).converted).to eq([])
    # The spec's own hold made the held one's folder and lock.
    expect(tree.reject { |file, _| file == dir(held.id) || file.start_with?("#{dir(held.id)}/") }).to eq(before)
  end

  it "skips a session taken between its check and its locks" do
    session = inline_session
    allow(Samagotchi::StartingMarker).to receive(:fresh?).and_return(false, true)
    report = run
    expect(step(report).skipped).to eq("starting" => [session.id])
    expect(metadata(session.id)).to have_key("messages")
  end

  it "puts the file back when what it wrote doesn't read back, and reports the session failed" do
    session = inline_session
    bytes = File.binread(path(session.id))
    allow(Samagotchi::SessionMessages).to receive(:read).and_return([])

    report = run

    expect(step(report).failed).to eq(session.id => "the messages read back differ")
    expect(File.binread(path(session.id))).to eq(bytes)
    expect(generations(session.id)).to eq([])
  end

  it "puts the file back when another key changed under it (a writer it didn't hold off)" do
    session = inline_session
    bytes = File.binread(path(session.id))
    allow(Samagotchi::SessionMessages).to receive(:split_file!).and_wrap_original do |original, file, **opts|
      original.call(file, **opts).tap { File.write(file, JSON.generate(JSON.parse(File.read(file)).merge("title" => "x"))) }
    end

    report = run

    expect(step(report).failed).to eq(session.id => "the session file's other keys changed")
    expect(File.binread(path(session.id))).to eq(bytes)
    expect(generations(session.id)).to eq([])
  end

  it "keeps the original beside the file, named in the failure, when putting it back fails too" do
    session = inline_session
    bytes = File.binread(path(session.id))
    allow(Samagotchi::SessionMessages).to receive(:read).and_return([])
    writes = 0
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content, **opts, &block|
      raise Errno::ENOSPC if file == path(session.id) && (writes += 1) == 2

      original.call(file, content, **opts, &block)
    end

    report = run

    kept = "#{path(session.id)}.premigrate"
    expect(step(report).failed).to eq(session.id => "the messages read back differ; putting the file back failed " \
                                                    "(Errno::ENOSPC: No space left on device), its original is in #{kept}")
    expect(File.binread(kept)).to eq(bytes)
    expect(step(run).skipped).to eq({})
  end

  it "says the file is left converted when keeping its original fails as well" do
    session = inline_session
    allow(Samagotchi::SessionMessages).to receive(:read).and_return([])
    writes = 0
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content, **opts, &block|
      raise Errno::ENOSPC if file == path(session.id) && (writes += 1) == 2

      original.call(file, content, **opts, &block)
    end
    allow(File).to receive(:binwrite).and_call_original
    allow(File).to receive(:binwrite).with(end_with(".premigrate"), anything).and_raise(Errno::ENOSPC)

    failure = step(run).failed.fetch(session.id)

    expect(failure).to start_with("the messages read back differ; putting the file back failed (Errno::ENOSPC")
    expect(failure).to end_with("keeping its original in #{path(session.id)}.premigrate failed " \
                                "(Errno::ENOSPC: No space left on device): the file is left converted")
  end

  it "skips a session whose file is not a list of messages, converting nothing" do
    session = inline_session
    data = metadata(session.id).merge("messages" => "not a list")
    File.write(path(session.id), JSON.generate(data))
    before = tree

    report = run

    expect([step(report).skipped, step(report).converted]).to eq([{ "messages not a list" => [session.id] }, []])
    expect(tree).to eq(before)
  end

  it "leaves no folder for a session deleted between its first look and its locks" do
    session = inline_session
    allow(described_class).to receive(:held_by).and_wrap_original do |original, id, state_dir|
      FileUtils.rm_rf([path(id), dir(id)])
      original.call(id, state_dir)
    end

    report = run

    expect(step(report).skipped).to eq("missing" => [session.id])
    expect([File.exist?(path(session.id)), Dir.exist?(dir(session.id))]).to eq([false, false])
  end

  it "converts archived sessions too" do
    session = inline_session
    Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
    expect(step(run).converted).to eq([session.id])
    expect(metadata(session.id)).to have_key("messages_log")
  end

  # compat shim messages_inline_beside_log: an older chi's turns saved
  # inline beside the log it kept.
  it "converts an older chi's inline messages beside a log, read after the log's" do
    session = inline_session
    run
    data = metadata(session.id)
    data["messages"] = [{ "role" => "user", "content" => "from 0.201" }]
    File.write(path(session.id), JSON.pretty_generate(data))

    expect(step(run).converted).to eq([session.id])
    expect(metadata(session.id)).not_to have_key("messages")
    expect(contents(session.id)).to eq(["You are chi.", "hi", "from 0.201"])
  end

  it "converts only session files: other JSON in the folder is no session" do
    inline_session
    File.write(File.join(state_dir, "schedules.json"), JSON.generate("schedules" => [], "messages" => []))
    File.write(File.join(state_dir, "not an id.json"), "{}")
    report = run
    expect([step(report).converted.size, step(report).skipped]).to eq([1, { "not a session" => ["schedules"] }])
    expect(JSON.parse(File.read(File.join(state_dir, "schedules.json")))).to have_key("messages")
  end

  it "refuses a send and a stop while it converts (the transition hold: being migrated); nothing signals it" do
    session = inline_session
    allow(Process).to receive(:kill).and_call_original
    result = nil
    stopped = nil
    allow(Samagotchi::SessionMessages).to receive(:split_file!).and_wrap_original do |original, *args, **opts|
      expect(Samagotchi::OwnerLock.for_session(session.id, state_dir: state_dir)).to have_attributes(kind: "migrating")
      sender = Thread.new do
        Samagotchi::SessionManager.deliver_turn(session.id, client_id: "cli:send", prompt: "hi", state_dir: state_dir,
                                                            bridge: -> { raise "no Bridge while migrating" })
      end
      join!(sender, "the send")
      result = sender.value
      stopper = Thread.new do
        Samagotchi::SessionManager.stop_session(session.id, state_dir: state_dir, lock_wait: 0.3)
      rescue Samagotchi::SessionTransition::Busy => e
        e
      end
      join!(stopper, "the stop")
      stopped = stopper.value
      original.call(*args, **opts)
    end

    expect(step(run).converted).to eq([session.id])
    expect(result).to have_attributes(status: :refused)
    expect(result.refusal_text).to include("being migrated")
    expect(stopped).to be_a(Samagotchi::SessionTransition::Busy)
    expect(stopped.message).to include("being migrated")
    expect(Process).not_to have_received(:kill)
    expect(File.exist?(File.join(dir(session.id), "stopped"))).to be(false)
    expect(Dir.glob(File.join(dir(session.id), "input", "*"))).to eq([])
  end

  # What takes no transition hold (a ring, a fresh verdict, a note, a
  # leaving worker's respawn) meets the owner lock the conversion holds as
  # migrating: each waits for it and lands, never refused as a session
  # being deleted.
  it "lets a ring, a verdict, a note and a respawn land past its hold, never as deleting" do
    session = inline_session
    id = session.id
    wrote = []
    resumed = []
    allow(Samagotchi::SessionManager).to receive(:resume_session) { |sid, **| resumed << sid }
    threads = {}
    alive = nil
    allow(Samagotchi::SessionMessages).to receive(:split_file!).and_wrap_original do |original, *args, **opts|
      threads[:ring] = Thread.new do
        Samagotchi::InboxDelivery.deliver(:ring, id, state_dir: state_dir, wake: true, start: ->(_) { :woken }) do
          wrote << :ring
          true
        end
      end
      threads[:verdict] = Thread.new do
        Samagotchi::InboxDelivery.deliver(:fresh_verdict, id, state_dir: state_dir, wake: false) do
          wrote << :verdict
          false
        end
      end
      threads[:note] = Thread.new do
        Samagotchi::NoteDelivery.deliver(id, text: "while it converts", source: "slack", state_dir: state_dir)
      end
      threads[:respawn] = Thread.new do
        Samagotchi::WorkerBoot.send(:respawn, id, state_dir: state_dir, session_dir: dir(id), result: :restart)
      end
      sleep 0.4 # sleep-ok: the conversion holds its locks while they meet them
      alive = threads.transform_values(&:alive?)
      original.call(*args, **opts)
    end

    expect(step(run).converted).to eq([id])
    values = threads.to_h { |name, thread| [name, join!(thread, name.to_s).value] }

    expect(alive).to eq(ring: true, verdict: true, note: true, respawn: true)
    expect(values[:ring]).to have_attributes(status: :queued, wake: :woken)
    expect(values[:verdict]).to have_attributes(status: :waits, wake: :none)
    expect(values[:note]).to have_attributes(id: id, status: :waits, queued: 1)
    expect(wrote).to contain_exactly(:ring, :verdict)
    expect(resumed).to eq([id])
  end

  it "has a worker started during its hold take the lock after it (past the worker's own wait), not exit" do
    session = inline_session
    boot = nil
    allow(Samagotchi::SessionMessages).to receive(:split_file!).and_wrap_original do |original, *args, **opts|
      boot = Thread.new { Samagotchi::WorkerBoot.send(:owner_lock_for, dir(session.id), 0.05) }
      sleep 0.3 # sleep-ok: the conversion holds its locks past the worker's own wait
      original.call(*args, **opts)
    end

    expect(step(run).converted).to eq([session.id])
    lock = join!(boot, "the worker's lock").value
    locks << lock if lock
    expect(lock).to have_attributes(kind: "worker")
    other = Thread.new { Samagotchi::WorkerBoot.send(:owner_lock_for, dir(session.id), 0.05) }
    expect(join!(other, "a second worker's lock").value).to be_nil
  end

  it "retries the worker lock when its first owner check finds the migrating holder gone" do
    session_dir = dir("session")
    acquired = Object.new
    allow(Samagotchi::OwnerLock).to receive(:acquire).and_return(nil, acquired)
    allow(Samagotchi::OwnerLock).to receive(:owner).and_return(nil)

    lock = Samagotchi::WorkerBoot.send(:owner_lock_for, session_dir, 0.05)

    expect(lock).to be(acquired)
    expect(Samagotchi::OwnerLock).to have_received(:owner).with(session_dir).once
    expect(Samagotchi::OwnerLock).to have_received(:acquire).with(session_dir, kind: "worker", wait: 0.05)
    expect(Samagotchi::OwnerLock).to have_received(:acquire).with(session_dir, kind: "worker",
                                                                   wait: Samagotchi::OwnerLock::MIGRATING_WAIT)
  end

  # A resume (chi --resume, --attach, a person's restart of a stopped
  # session) meeting the hold starts the worker, which waits for the lock
  # (WorkerBoot#owner_lock_for), rather than taking it for a live one.
  it "has a resume during its hold spawn the worker, not read it as live" do
    session = inline_session
    allow(Samagotchi::SessionManager).to receive(:spawn_worker_for_session)
    locks << Samagotchi::OwnerLock.acquire(dir(session.id), kind: Samagotchi::OwnerLock::MIGRATING)
    outcome = nil
    Samagotchi::SessionManager.resume_session(session.id, state_dir: state_dir) { |done| outcome = done }
    expect(outcome).to eq(:woken)
    expect(Samagotchi::SessionManager).to have_received(:spawn_worker_for_session).once
  end

  it "is no worker a stop signals, even met without its transition hold" do
    session = inline_session
    allow(Process).to receive(:kill)
    locks << Samagotchi::OwnerLock.acquire(dir(session.id), kind: Samagotchi::OwnerLock::MIGRATING)
    Samagotchi::SessionManager.stop_session(session.id, state_dir: state_dir)
    expect(Process).not_to have_received(:kill)
  end

  describe "chi sessions migrate" do
    def migrate(*args, split: "1")
      out = StringIO.new
      err = StringIO.new
      code = with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => split) do
        Samagotchi::SessionsCommand.new(["migrate", *args], stdout: out, stderr: err).run
      end
      [out.string, err.string, code]
    end

    it "refuses to convert while session.split_messages is off, writing nothing; --dry-run still reports" do
      session = inline_session
      before = tree
      out, err, code = migrate(split: "false")
      expect([out, code]).to eq(["", 2])
      expect(err).to include("split sessions read as empty in chi 0.201.0 and older: turn on session.split_messages first")
      expect(tree).to eq(before)

      out, _err, code = migrate("--dry-run", split: "false")
      expect(code).to eq(0)
      expect(out).to include("session-split-messages (v1): would convert 1", "Run without --dry-run to convert.")
      expect(metadata(session.id)).to have_key("messages")
    end

    it "converts an inline session when split_messages is unset and therefore uses its default" do
      session = inline_session

      _out, _err, code = migrate(split: nil)

      expect(code).to eq(0)
      expect(metadata(session.id)).to have_key("messages_log")
      expect(generations(session.id)).to contain_exactly(metadata(session.id)["messages_log"]["file"])
      expect(contents(session.id)).to eq(["You are chi.", "hi"])
    end

    it "converts the sessions given by --id (a prefix too), and reports as JSON" do
      one = inline_session
      other = inline_session
      out, _err, code = migrate("--id", one.id[0, 13], "--json")
      expect(code).to eq(0)
      report = JSON.parse(out)
      expect(report["steps"].first).to include("id" => "session-split-messages", "converted" => [one.id])
      expect(metadata(other.id)).to have_key("messages")
    end

    it "converts a session named twice (by its id and a prefix) once" do
      session = inline_session
      out, _err, code = migrate("--id", session.id, "--id", session.id[0, 13], "--json")
      expect(code).to eq(0)
      expect(JSON.parse(out)["steps"].first).to include("converted" => [session.id], "done" => 0)
    end

    it "refuses an --id that names no session (or is no id), converting nothing" do
      session = inline_session
      _out, err, code = migrate("--id", "../x", "--id", "nosuch")
      expect([err, code]).to eq(["chi sessions migrate: no session ../x, nosuch\n", 1])
      expect(metadata(session.id)).to have_key("messages")
    end

    it "says what it converted, and exits 1 when one failed" do
      inline_session
      out, _err, code = migrate
      expect([out, code]).to match([/converted 1 \(session files [\d.]+ MB -> [\d.]+ MB\), already done 0, skipped 0, failed 0/, 0])

      broken = inline_session
      allow(Samagotchi::SessionMessages).to receive(:split_file!).and_raise(Errno::ENOSPC)
      out, _err, code = migrate
      expect(code).to eq(1)
      expect(out).to include("failed #{broken.id}: Errno::ENOSPC")
    end
  end
end
