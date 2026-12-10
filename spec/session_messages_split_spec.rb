# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session"

# session.split_messages: a session's messages in their own file,
# <id>/messages-<gen>.jsonl, which <id>.json names (messages_log: the
# generation's file and its committed count and bytes). A save appends the
# new lines when only lines were added since the last commit, else writes a
# new generation; <id>.json is the one commit point. Every example runs with
# the setting on unless it says otherwise.
RSpec.describe "SessionMessages: the split store (session.split_messages)" do
  let(:tmpdir) { Dir.mktmpdir("session-split") }
  let(:log) { File.join(tmpdir, "chi.log") }

  around { |example| with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") { example.run } }
  before { Samagotchi::Log.configure(path: log, level: :info) }
  after { FileUtils.rm_rf(tmpdir) }

  def session_class = Samagotchi::Session
  def head(text = "You are chi.") = { role: "system", content: text }
  def user(text) = { role: "user", content: text }
  def model(text) = { role: "model", content: text }

  def new_session(messages = [head, user("hi")])
    session_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", messages: messages)
  end

  def save(session) = session.save(state_dir: tmpdir)
  def load(id) = session_class.load(id, state_dir: tmpdir)
  def path(id) = session_class.session_file(id, state_dir: tmpdir)
  def dir(id) = session_class.session_dir(id, state_dir: tmpdir)
  def metadata(id) = JSON.parse(File.read(path(id)))
  def generation(id) = metadata(id).fetch("messages_log").fetch("file")
  def generation_path(id, file = generation(id)) = File.join(dir(id), file)
  def jsonl(id) = File.binread(generation_path(id))
  def generations(id) = Dir.glob(File.join(dir(id), "messages-*.jsonl")).map { |p| File.basename(p) }.sort
  def contents(id) = load(id).messages.map { |message| message[:content] }
  def line(message) = "#{JSON.generate(Samagotchi::SessionMessages.dump([message]).first)}\n"
  def age(file, seconds = 120) = File.utime(Time.now - seconds, Time.now - seconds, file)

  def shapes
    return [] unless File.exist?(log)

    records = File.open(log) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.event == "save_shape" } }
    records.map { |r| r.fields.except("ms") }
  end

  def logged?(event) = File.exist?(log) && File.read(log).include?(" #{event}")

  it "splits a first save by default when the environment setting is unset" do
    with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => nil) do
      expect(Samagotchi::SessionMessages.split?).to be(true)
      session = new_session
      save(session)

      expect(metadata(session.id)).to have_key("messages_log")
      expect(metadata(session.id)).not_to have_key("messages")
      expect(generations(session.id)).to contain_exactly(generation(session.id))
    end
  end

  it "writes the messages beside the metadata: no messages key, the log named, one line per message" do
    session = new_session
    save(session)

    meta = metadata(session.id)
    expect(meta).not_to have_key("messages")
    expect(meta["messages_log"]).to eq("v" => 1, "file" => generation(session.id), "count" => 2,
                                       "bytes" => jsonl(session.id).bytesize)
    expect(generation(session.id)).to match(/\Amessages-[0-9a-f]{8}\.jsonl\z/)
    expect(jsonl(session.id)).to eq(line(head) + line(user("hi")))
    expect(contents(session.id)).to eq(["You are chi.", "hi"])
    expect(load(session.id).newer_writer?).to be(false)
    expect(shapes).to eq([{ "shape" => "new", "count" => "2", "store" => "split", "by" => "rewrite",
                            "wrote" => (File.size(path(session.id)) + jsonl(session.id).bytesize).to_s }])
  end

  describe "the setting off" do
    it "keeps a session read split split, and writes a new one inline" do
      session = new_session
      save(session)
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") do
        loaded = load(session.id)
        loaded.messages << user("more")
        save(loaded)
        expect(metadata(session.id).keys).to include("messages_log")
        expect(metadata(session.id).keys).not_to include("messages")
        expect(contents(session.id)).to eq(["You are chi.", "hi", "more"])

        inline = new_session
        save(inline)
        expect(metadata(inline.id)["messages"].size).to eq(2)
        expect(metadata(inline.id)).not_to have_key("messages_log")
        expect(Dir.exist?(dir(inline.id))).to be(false)
      end
    end

    it "lets go of the messages it read after an inline save; turned on, it counts from the last save, not the load" do
      session = nil
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") do
        id = new_session.tap { |fresh| save(fresh) }.id
        session = load(id)
        session.messages << user("more")
        save(session)
        expect(session.instance_variable_get(:@messages_store).instance_variable_get(:@read)).to be_nil
      end
      session.messages << user("after")
      save(session)

      expect(shapes.last).to include("shape" => "append", "added" => "1", "saved" => "3", "count" => "4",
                                     "store" => "split", "by" => "rewrite")
      expect(contents(session.id)).to eq(["You are chi.", "hi", "more", "after"])
    end
  end

  describe "a save" do
    it "appends the new lines to the same generation and rewrites the metadata" do
      session = new_session
      save(session)
      file = generation(session.id)
      before = jsonl(session.id)
      session.messages << user("more") << model("ok")
      save(session)

      expect(generation(session.id)).to eq(file)
      expect(jsonl(session.id)).to eq(before + line(user("more")) + line(model("ok")))
      expect(metadata(session.id)["messages_log"]).to include("count" => 4, "bytes" => jsonl(session.id).bytesize)
      expect(shapes.last).to include("shape" => "append", "added" => "2", "saved" => "2", "count" => "4",
                                     "store" => "split", "by" => "append")
      expect(shapes.last["wrote"].to_i).to eq(File.size(path(session.id)) + (line(user("more")) + line(model("ok"))).bytesize)
    end

    it "rewrites at the first message edited in place, into a new generation holding the edit" do
      session = new_session([head, user("one"), model("two"), user("three")])
      save(session)
      old = generation(session.id)
      session.messages[1][:content] = "edited"
      save(session)

      expect(generation(session.id)).not_to eq(old)
      expect(contents(session.id)).to eq(["You are chi.", "edited", "two", "three"])
      expect(shapes.last).to include("shape" => "rewrite", "at" => "1", "store" => "split", "by" => "rewrite")
    end

    it "writes a changed head into a new generation; the old one stays until it is older than the grace" do
      session = new_session
      save(session)
      old = generation(session.id)
      age(generation_path(session.id, old))
      session.messages[0] = head("You are chi, v2.")
      save(session)

      expect(shapes.last).to include("shape" => "head", "store" => "split", "by" => "rewrite")
      expect(generations(session.id)).to contain_exactly(old, generation(session.id))
      age(generation_path(session.id, old))
      session.messages[0] = head("You are chi, v3.")
      save(session)
      expect(generations(session.id)).not_to include(old)
      expect(generations(session.id).size).to eq(2)
      expect(contents(session.id).first).to eq("You are chi, v3.")
    end

    it "saves a running turn's checkpoint, then the real messages at its end, with no interrupted turn left" do
      session = new_session
      save(session)
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.turn_checkpoint = { messages: session.messages + [user("task"), model("step")],
                                  marker: Samagotchi::InterruptedTurn.new(id: "t1", iteration: 1) }
      save(session)
      expect(contents(session.id)).to eq(["You are chi.", "hi", "task", "step"])
      expect(metadata(session.id)).to have_key("interrupted_turn")

      session.status = Samagotchi::Session::STATUS_IDLE
      session.turn_checkpoint = nil
      session.messages.push(user("task"), model("done"))
      save(session)
      expect(saved_messages(session.id, state_dir: tmpdir)).to eq(Samagotchi::SessionMessages.dump(session.messages))
      expect(metadata(session.id)["interrupted_turn"]).to be_nil
      expect(shapes.map { |shape| shape["shape"] }).to eq(%w[new append rewrite])
    end

    it "never writes over another Session object's lines for the same id: it sees foreign metadata and rewrites" do
      session = new_session
      save(session)
      one = load(session.id)
      two = load(session.id)
      one.messages << user("from one")
      save(one)
      ones = generation(session.id)
      written = jsonl(session.id)
      two.messages << user("from two")
      save(two)

      expect(generation(session.id)).not_to eq(ones)
      expect(File.binread(generation_path(session.id, ones))).to eq(written)
      expect(contents(session.id)).to eq(["You are chi.", "hi", "from two"])
      expect(shapes.last).to include("by" => "rewrite")
    end

    it "keeps the generation another Session made for the grace when one read inline rewrites over it" do
      id = nil
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") { id = new_session.tap { |fresh| save(fresh) }.id }
      one = load(id)
      two = load(id)
      two.messages << user("from two")
      save(two)
      twos = generation(id)
      age(generation_path(id, twos))
      one.messages << user("from one")
      save(one)

      expect(generations(id)).to contain_exactly(twos, generation(id))
      expect(contents(id)).to eq(["You are chi.", "hi", "from one"])
    end

    it "removes a new generation whose write failed, and raises" do
      session = new_session
      allow(File).to receive(:open).and_wrap_original do |original, file, *args, **opts, &block|
        next original.call(file, *args, **opts, &block) unless File.basename(file.to_s).start_with?("messages-")

        original.call(file, *args, **opts) do |io|
          io.write('{"role')
          io.define_singleton_method(:write) { |*| raise Errno::ENOSPC, file }
          block.call(io)
        end
      end

      expect { save(session) }.to raise_error(Errno::ENOSPC)
      expect(generations(session.id)).to eq([])
    end

    it "has the appended lines in the file before <id>.json names them" do
      session = new_session
      save(session)
      seen = nil
      allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content, **opts, &block|
        seen = File.size(generation_path(session.id)) if file == path(session.id)
        original.call(file, content, **opts, &block)
      end
      session.messages << user("more")
      save(session)
      expect(seen).to eq(metadata(session.id)["messages_log"]["bytes"])
    end

    it "renames <id>.json on every save, so the hub's [mtime, size] key and changed_since see an append" do
      session = new_session
      save(session)
      before = File.stat(path(session.id))
      session.messages << user("more")
      save(session)
      after = File.stat(path(session.id))
      expect([after.ino, after.size]).not_to eq([before.ino, before.size])
    end
  end

  describe "a crash" do
    def synced_before_commit
      calls = []
      allow(Samagotchi::SessionMessages).to receive(:sync!).and_wrap_original do |original, io|
        calls << [:sync, File.basename(io.path), io.size]
        original.call(io)
      end
      allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, path, *rest, **opts, &check|
        calls << [:commit, File.basename(path)]
        original.call(path, *rest, **opts, &check)
      end
      yield
      calls
    end

    it "syncs a rewrite's new generation, whole, before <id>.json names it" do
      session = new_session
      calls = synced_before_commit { save(session) }

      expect(calls).to eq([[:sync, generation(session.id), jsonl(session.id).bytesize],
                           [:commit, File.basename(path(session.id))]])
    end

    it "syncs an append's bytes before <id>.json names them" do
      session = new_session
      save(session)
      session.messages << model("two")
      calls = synced_before_commit { save(session) }

      expect(shapes.last).to include("by" => "append")
      expect(calls).to eq([[:sync, generation(session.id), jsonl(session.id).bytesize],
                           [:commit, File.basename(path(session.id))]])
    end

    it "leaves a torn line past the committed bytes: the load reads the committed ones, the next save cuts it" do
      session = new_session
      save(session)
      committed = jsonl(session.id)
      File.open(generation_path(session.id), "ab") { |io| io.write('{"role":"us') }

      expect(contents(session.id)).to eq(["You are chi.", "hi"])
      session.messages << user("next")
      save(session)
      expect(jsonl(session.id)).to eq(committed + line(user("next")))
    end

    it "leaves whole lines past the committed bytes (an append without its metadata): ignored, then cut" do
      session = new_session
      save(session)
      committed = jsonl(session.id)
      File.open(generation_path(session.id), "ab") { |io| io.write(line(user("ghost"))) }

      expect(contents(session.id)).to eq(["You are chi.", "hi"])
      loaded = load(session.id)
      loaded.messages << user("real")
      save(loaded)
      expect(jsonl(session.id)).to eq(committed + line(user("real")))
    end

    it "leaves a new generation without its metadata: read the old one, the stray removed once older than the grace" do
      session = new_session
      save(session)
      stray = File.join(dir(session.id), "messages-0badc0de.jsonl")
      File.binwrite(stray, line(head("never committed")))

      expect(contents(session.id)).to eq(["You are chi.", "hi"])
      fresh = load(session.id)
      fresh.messages << user("more")
      save(fresh)
      expect(generations(session.id)).to include("messages-0badc0de.jsonl")

      age(stray)
      later = load(session.id)
      later.messages << user("again")
      save(later)
      expect(generations(session.id)).to eq([generation(session.id)])
      expect(contents(session.id)).to eq(["You are chi.", "hi", "more", "again"])
    end

    it "leaves a folder with a generation and no <id>.json on a first save: no session, the folder an orphan's" do
      session = new_session
      FileUtils.mkdir_p(dir(session.id))
      File.binwrite(File.join(dir(session.id), "messages-0badc0de.jsonl"), line(head))

      expect(session_class.exist?(session.id, state_dir: tmpdir)).to be(false)
      require "samagotchi/session_manager"
      expect(Samagotchi::SessionManager.empty_session_dir?(dir(session.id))).to be(true)
      File.utime(Time.now - 7200, Time.now - 7200, dir(session.id))
      require "samagotchi/session_retention"
      Samagotchi::SessionRetention.prune(state_dir: tmpdir, days: 14, max_count: 500)
      expect(Dir.exist?(dir(session.id))).to be(false)
    end
  end

  describe "the retention sweep's pass over the folder (SessionMessages.sweep_strays)" do
    def strays(id) = generations(id) - [generation(id)]

    it "removes what a rewrite replaced past the grace, keeping the named generation" do
      session = new_session
      save(session)
      replaced = generation(session.id)
      session.messages[0][:content] = "rewritten head"
      save(session)
      expect(strays(session.id)).to eq([replaced])
      age(File.join(dir(session.id), replaced))

      expect(Samagotchi::SessionMessages.sweep_strays(path(session.id))).to eq([replaced])
      expect(generations(session.id)).to eq([generation(session.id)])
      expect(contents(session.id)).to eq(["rewritten head", "hi"])
    end

    it "keeps a replaced generation younger than the grace" do
      session = new_session
      save(session)
      session.messages[0][:content] = "rewritten head"
      save(session)

      expect(Samagotchi::SessionMessages.sweep_strays(path(session.id))).to be_empty
      expect(generations(session.id).size).to eq(2)
    end

    it "leaves the folder alone when the metadata doesn't parse or names a malformed log" do
      session = new_session
      save(session)
      original = File.read(path(session.id))
      stray = File.join(dir(session.id), "messages-0badc0de.jsonl")
      File.binwrite(stray, line(head))
      age(stray)

      File.write(path(session.id), "{not json")
      expect(Samagotchi::SessionMessages.sweep_strays(path(session.id))).to be_empty
      expect(File).to exist(stray)

      meta = JSON.parse(original)
      meta["messages_log"]["v"] = 2
      File.write(path(session.id), "#{JSON.pretty_generate(meta)}\n")
      expect(Samagotchi::SessionMessages.sweep_strays(path(session.id))).to be_empty
      expect(File).to exist(stray)

      File.write(path(session.id), original)
      expect(Samagotchi::SessionMessages.sweep_strays(path(session.id))).to eq(["messages-0badc0de.jsonl"])
    end
  end

  describe "a messages file that doesn't match its metadata" do
    it "fails closed when the generation is shorter than its committed bytes; the owner's next save writes memory" do
      session = new_session([head, user("one"), model("two")])
      save(session)
      File.truncate(generation_path(session.id), jsonl(session.id).bytesize - 5)

      expect { load(session.id) }.to raise_error(ArgumentError, /Session file corrupted/)
      old = generation(session.id)
      session.messages << user("three")
      save(session)
      expect(generation(session.id)).not_to eq(old)
      expect(contents(session.id)).to eq(["You are chi.", "one", "two", "three"])
      expect(shapes.last).to include("shape" => "append", "by" => "rewrite")
    end

    it "lists it as a broken row (damaged: the full load's words); a metadata-only load still says corrupted" do
      session = new_session([head, user("one"), model("two")])
      session.title = "plan review"
      save(session)
      File.truncate(generation_path(session.id), jsonl(session.id).bytesize - 5)
      committed = metadata(session.id).dig("messages_log", "bytes")
      words = "#{generation(session.id)} holds #{committed - 5} of its #{committed} committed bytes"

      row = session_class.summary_from_file(path(session.id))
      expect([row.id, row.title, row.damaged]).to eq([session.id, "plan review", words])
      expect(session_class.list(state_dir: tmpdir).map { |s| [s.id, s.damaged] }).to eq([[session.id, words]])
      expect { row.save(state_dir: tmpdir) }.to raise_error(Samagotchi::Session::LoadedWithoutMessages)
      expect { session_class.load(session.id, state_dir: tmpdir, messages: false) }
        .to raise_error(ArgumentError, "Session file corrupted (#{session.id}): #{words}")
    end

    it "lists it as a broken row when the committed generation was deleted by hand (after one fresh read)" do
      session = new_session
      save(session)
      File.delete(generation_path(session.id))

      expect(session_class.summary_from_file(path(session.id)).damaged).to eq("#{generation(session.id)} is gone")
      expect { session_class.load(session.id, state_dir: tmpdir, messages: false) }
        .to raise_error(ArgumentError, /Session file corrupted .*is gone/)
    end

    it "lists a healthy one with no damage, and leaves out a broken one missing a required field" do
      healthy = new_session
      save(healthy)
      expect(session_class.summary_from_file(path(healthy.id)).damaged).to be_nil

      File.delete(generation_path(healthy.id))
      File.write(path(healthy.id), JSON.generate(metadata(healthy.id).except("model_name")))
      expect(session_class.summary_from_file(path(healthy.id))).to be_nil
      expect(session_class.list(state_dir: tmpdir)).to be_empty
    end

    it "fails closed on a count that isn't the file's" do
      session = new_session
      save(session)
      meta = metadata(session.id)
      meta["messages_log"]["count"] = 3
      File.write(path(session.id), JSON.pretty_generate(meta))

      expect { load(session.id) }.to raise_error(ArgumentError, /Session file corrupted/)
      expect { saved_messages(session.id, state_dir: tmpdir) }.to raise_error(Samagotchi::SessionMessages::Corrupt)
    end

    it "fails closed, after one fresh read of <id>.json, when the committed generation was deleted by hand" do
      session = new_session
      save(session)
      File.delete(generation_path(session.id))
      allow(File).to receive(:read).and_call_original

      expect { load(session.id) }.to raise_error(ArgumentError, /Session file corrupted/)
      expect(File).to have_received(:read).with(path(session.id)).twice
    end
  end

  describe "a reader while the owner rewrites" do
    it "reads the generation its metadata named, its committed bytes unchanged by two quick rewrites" do
      session = new_session
      save(session)
      stale = metadata(session.id)
      session.messages[0] = head("v2")
      save(session)
      session.messages[0] = head("v3")
      save(session)

      expect(Samagotchi::SessionMessages.of_file(stale, path: path(session.id)).map { |m| m["content"] })
        .to eq(["You are chi.", "hi"])
      expect(generations(session.id).size).to eq(3)
    end

    it "reads <id>.json again when the generation it named is gone: the messages and the rest from the fresh file" do
      session = new_session
      session.title = "old title"
      save(session)
      stale_text = File.read(path(session.id))
      stale = JSON.parse(stale_text)
      first = generation(session.id)
      session.messages[0] = head("v2")
      session.title = "new title"
      save(session)
      File.delete(generation_path(session.id, first))

      expect { Samagotchi::SessionMessages.of_file(stale, path: path(session.id)) }
        .to raise_error(Samagotchi::SessionMessages::Gone)
      reads = 0
      allow(File).to receive(:read).and_wrap_original do |original, *args, **opts|
        args.first == path(session.id) && (reads += 1) == 1 ? stale_text : original.call(*args, **opts)
      end
      loaded = load(session.id)
      expect([loaded.title, loaded.messages.first[:content], reads]).to eq(["new title", "v2", 2])
    end

    it "raises NotFound for a session whose <id>.json went between the two reads" do
      session = new_session
      save(session)
      stale_text = File.read(path(session.id))
      File.delete(generation_path(session.id))
      reads = 0
      allow(File).to receive(:read).and_wrap_original do |original, *args, **opts|
        next original.call(*args, **opts) unless args.first == path(session.id)

        (reads += 1) == 1 ? stale_text : raise(Errno::ENOENT, path(session.id))
      end
      expect { load(session.id) }.to raise_error(Samagotchi::Session::NotFound)
    end

    it "reads no messages file for a load without messages" do
      session = new_session
      save(session)
      allow(File).to receive(:open).and_call_original
      bare = session_class.load(session.id, state_dir: tmpdir, messages: false)
      expect(bare.messages).to eq([])
      expect(File).not_to have_received(:open).with(generation_path(session.id), any_args)
    end
  end

  describe "a deleted session" do
    it "skips the save when <id>.json is gone (save_skipped_deleted), recreating neither it nor the folder" do
      session = new_session
      save(session)
      loaded = load(session.id)
      FileUtils.rm_rf(dir(session.id))
      File.delete(path(session.id))
      loaded.messages << user("late")
      save(loaded)

      expect([File.exist?(path(session.id)), Dir.exist?(dir(session.id))]).to eq([false, false])
      expect(logged?("save_skipped_deleted")).to be(true)
    end

    it "skips the save when the session goes between the check and the append" do
      session = new_session
      save(session)
      loaded = load(session.id)
      target = generation_path(session.id)
      allow(File).to receive(:open).and_wrap_original do |original, file, *args, **opts, &block|
        if file == target
          File.delete(path(session.id))
          FileUtils.rm_rf(dir(session.id))
        end
        original.call(file, *args, **opts, &block)
      end
      loaded.messages << user("late")
      save(loaded)

      expect([File.exist?(path(session.id)), Dir.exist?(dir(session.id))]).to eq([false, false])
      expect(logged?("save_skipped_deleted")).to be(true)
    end

    it "skips the save when the session goes during a rewrite, leaving neither its new generation nor the folder" do
      session = new_session
      save(session)
      loaded = load(session.id)
      deleted = false
      allow(FileUtils).to receive(:mkdir_p).and_wrap_original do |original, target, **opts|
        if target == dir(session.id) && !deleted
          deleted = true
          File.delete(path(session.id))
          FileUtils.rm_rf(dir(session.id))
        end
        original.call(target, **opts)
      end
      loaded.messages[0] = head("changed")
      save(loaded)

      expect([deleted, File.exist?(path(session.id)), Dir.exist?(dir(session.id))]).to eq([true, false, false])
      expect(logged?("save_skipped_deleted")).to be(true)
    end

    it "rewrites from memory when only the generation is gone and <id>.json is there" do
      session = new_session
      save(session)
      File.delete(generation_path(session.id))
      session.messages << user("more")
      save(session)
      expect(contents(session.id)).to eq(["You are chi.", "hi", "more"])
      expect(logged?("save_skipped_deleted")).to be(false)
    end

    it "rewrites when the generation it appends to was unlinked before the metadata named it again" do
      session = new_session
      save(session)
      target = generation_path(session.id)
      allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content, **opts, &block|
        File.delete(target) if file == path(session.id) && File.exist?(target)
        original.call(file, content, **opts, &block)
      end
      session.messages << user("more")
      save(session)

      expect(generation_path(session.id)).not_to eq(target)
      expect(contents(session.id)).to eq(["You are chi.", "hi", "more"])
    end
  end

  # compat shim messages_inline_beside_log: chi 0.201.0 and older read a
  # split session as no messages and save their own inline, keeping
  # messages_log as a key they don't know.
  describe "an older chi's save beside the log" do
    def older_save(id, messages)
      meta = metadata(id)
      meta["messages"] = Samagotchi::SessionMessages.dump(messages)
      meta["written_by"] = "0.201.0"
      File.write(path(id), "#{JSON.pretty_generate(meta)}\n")
    end

    it "reads the log's messages, then the inline ones, the inline head in the log's place; the next save is split" do
      session = new_session([head, user("u1"), model("a1")])
      save(session)
      older_save(session.id, [head("older head"), user("u2"), model("a2")])

      loaded = load(session.id)
      expect(loaded.messages.map { |m| m[:content] }).to eq(["older head", "u1", "a1", "u2", "a2"])
      expect(loaded.newer_writer?).to be(false)
      save(loaded)
      expect(metadata(session.id)).not_to have_key("messages")
      expect(contents(session.id)).to eq(["older head", "u1", "a1", "u2", "a2"])
      expect(shapes.last).to include("by" => "rewrite")
    end

    it "puts the inline head first when the log holds none (a session saved before its first turn)" do
      session = new_session([])
      save(session)
      older_save(session.id, [head("older head"), user("u1")])
      expect(contents(session.id)).to eq(["older head", "u1"])
    end

    it "reads messages: [] beside the log as the log alone" do
      session = new_session
      save(session)
      older_save(session.id, [])
      expect(contents(session.id)).to eq(["You are chi.", "hi"])
    end

    it "rewrites when the owner's own Session saves after an older chi wrote inline beside its log" do
      session = new_session([head, user("u1")])
      save(session)
      older_save(session.id, [head, user("u2")])
      session.messages << user("owner's")
      save(session)
      expect(metadata(session.id)).not_to have_key("messages")
      expect(shapes.last).to include("by" => "rewrite")
    end
  end

  it "lets a spec rewrite a split file's messages as a hand would (rewrite_saved_messages)" do
    session = new_session
    save(session)
    rewrite_saved_messages(session.id, state_dir: tmpdir) { |messages| messages + [{ "role" => "user", "content" => "added" }] }
    expect(contents(session.id)).to eq(["You are chi.", "hi", "added"])
    expect(metadata(session.id)).not_to have_key("messages")
  end

  it "writes a fork's first save into its own folder and generation, the parent's files untouched" do
    parent = new_session
    save(parent)
    before = [File.binread(path(parent.id)), jsonl(parent.id)]
    child = session_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                      messages: load(parent.id).messages, parent_id: parent.id)
    child.messages << user("child")
    save(child)

    expect([File.binread(path(parent.id)), jsonl(parent.id)]).to eq(before)
    expect(contents(child.id)).to eq(["You are chi.", "hi", "child"])
    expect(generations(child.id)).to eq([generation(child.id)])
  end

  it "keeps one save per path at a time across Session objects (SessionMessages.locked)" do
    session = new_session
    save(session)
    other = load(session.id)
    entered = Queue.new
    release = Queue.new
    thread = Thread.new do
      Samagotchi::SessionMessages.locked(File.join(tmpdir, ".", "#{session.id}.json")) do
        entered << true
        release.pop
      end
    end
    pop!(entered, "the lock taken")
    saver = Thread.new { save(other) }
    expect(saver.join(0.2)).to be_nil
    release << true
    join!(thread, "the lock's holder")
    join!(saver, "the waiting save")
  end

  it "drops a path's lock entry once no thread holds or waits for it" do
    sessions = Array.new(3) { new_session }
    sessions.each { |session| save(session) }
    table = Samagotchi::SessionMessages.instance_variable_get(:@locks)
    expect(table).to be_empty
  end

  it "serializes two threads on one path while another path's entry comes and goes" do
    first = new_session
    second = new_session
    save(first)
    save(second)
    table = Samagotchi::SessionMessages.instance_variable_get(:@locks)
    key = File.expand_path(path(first.id))
    other_key = File.expand_path(path(second.id))
    entered = Queue.new
    release = Queue.new
    holder = Thread.new do
      Samagotchi::SessionMessages.locked(path(first.id)) do
        entered << true
        release.pop
      end
    end
    pop!(entered, "the holder in")
    other = Thread.new { Samagotchi::SessionMessages.locked(path(second.id)) { :done } }
    join!(other, "the other path's save")
    expect(table).to include(key)
    expect(table).not_to include(other_key)
    waiter = Thread.new { Samagotchi::SessionMessages.locked(path(first.id)) { :waited } }
    expect(waiter.join(0.2)).to be_nil
    release << true
    join!(holder, "the holder out")
    join!(waiter, "the waiting thread")
    expect(table).to be_empty
  ensure
    release << true if holder&.alive?
    holder&.join
  end

  # messages_log v1, frozen: a chi that reads it (R+1 reading R's files)
  # depends on these keys and this line form.
  it "keeps messages_log v1's shape (golden)" do
    fixtures = File.expand_path("fixtures/session_messages", __dir__)
    id = "11111111-2222-3333-4444-555555555555"
    FileUtils.cp(File.join(fixtures, "input.json"), path(id))
    with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") { @session = load(id) }
    @session.save(state_dir: tmpdir, now: Time.utc(2026, 12, 5, 12, 0, 0))
    meta = metadata(id)
    golden = File.expand_path("fixtures/session_messages_log", __dir__)
    masked = File.read(path(id)).sub(/messages-[0-9a-f]{8}\.jsonl/, "messages-GEN.jsonl")
                 .sub(%("written_by": "#{Samagotchi::VERSION}"), '"written_by": "VERSION"')
    if ENV["UPDATE_GOLDENS"]
      FileUtils.mkdir_p(golden)
      File.write(File.join(golden, "metadata.json"), masked)
      File.binwrite(File.join(golden, "messages.jsonl"), jsonl(id))
    end
    expect(masked).to eq(File.read(File.join(golden, "metadata.json")))
    expect(jsonl(id)).to eq(File.binread(File.join(golden, "messages.jsonl")))
    expect(meta["messages_log"].keys).to eq(%w[v file count bytes])
  end

  it "reads back every golden fixture's messages as written (one JSON line each)" do
    files = Dir.glob(File.expand_path("fixtures/{session_goldens,session_messages}/*.json", __dir__))
    messages = files.flat_map do |file|
      data = JSON.parse(File.read(file))
      data.is_a?(Hash) && data["messages"].is_a?(Array) ? data["messages"] : []
    end
    expect(messages.size).to be > 10
    lines = Samagotchi::SessionMessages.dump(messages).map { |message| JSON.generate(message) }
    expect(lines.none? { |text| text.include?("\n") }).to be(true)
    expect(lines.map { |text| JSON.parse(text) }).to eq(Samagotchi::SessionMessages.dump(messages))
  end

  # A locale that isn't UTF-8 (LC_ALL=C without Utf8Default, ja_JP.eucJP,
  # which Utf8Default leaves alone): Ruby reads files in that encoding, and
  # <id>.json holds the user's text (its preview).
  describe "under a locale that isn't UTF-8" do
    around do |example|
      saved = Encoding.default_external
      verbose = $VERBOSE
      $VERBOSE = nil # Encoding.default_external= warns
      example.run
    ensure
      Encoding.default_external = saved
      $VERBOSE = verbose
    end

    let(:text) { "café — “Привет”" }

    [Encoding::US_ASCII, Encoding::EUC_JP].each do |encoding|
      it "saves a session with non-English text again, and reads it back, as #{encoding}" do
        session = new_session([head, user(text)])
        save(session)
        Encoding.default_external = encoding
        session.messages << model("ok")

        expect { save(session) }.not_to raise_error
        expect(contents(session.id)).to eq(["You are chi.", text, "ok"])
      end

      it "lists a session with a non-English preview, as #{encoding}" do
        session = new_session([head, user(text)])
        save(session)
        Encoding.default_external = encoding

        expect(session_class.summary_from_file(path(session.id)).first_preview).to eq(session.first_preview)
      end
    end
  end
end
