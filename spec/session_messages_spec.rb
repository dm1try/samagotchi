# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session"

RSpec.describe "Session file bytes (SessionMessages)" do
  around { |example| with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") { example.run } }

  let(:tmpdir) { Dir.mktmpdir("session-messages-spec") }
  let(:fixtures) { File.expand_path("fixtures/session_messages", __dir__) }
  let(:id) { "11111111-2222-3333-4444-555555555555" }
  let(:now) { Time.utc(2026, 12, 5, 12, 0, 0) }

  after { FileUtils.rm_rf(tmpdir) }

  # The pinned file was written by the chi before SessionMessages (main
  # 938e60df3); only written_by moves with the version.
  def pinned(name) = File.binread(File.join(fixtures, name)).sub('"written_by": "VERSION"', %("written_by": "#{Samagotchi::VERSION}"))

  def expect_pinned(name, bytes)
    path = File.join(fixtures, name)
    if ENV["UPDATE_SESSION_BYTES"]
      File.binwrite(path, bytes.sub(%("written_by": "#{Samagotchi::VERSION}"), '"written_by": "VERSION"'))
    else
      expect(bytes).to eq(pinned(name)), "run with UPDATE_SESSION_BYTES=1 only when the format changes on purpose"
    end
  end

  def loaded
    FileUtils.cp(File.join(fixtures, "input.json"), File.join(tmpdir, "#{id}.json"))
    Samagotchi::Session.load(id, state_dir: tmpdir)
  end

  def saved_bytes(session)
    session.save(state_dir: tmpdir, now: now)
    File.binread(Samagotchi::Session.session_file(id, state_dir: tmpdir))
  end

  it "saves a loaded session unchanged as the bytes it always did" do
    expect_pinned("resaved.json", saved_bytes(loaded))
  end

  it "saves messages added in memory (symbol keys, nested ones, a symbol value, bytes that aren't UTF-8) as it always did" do
    session = loaded
    session.messages << { role: "user", content: "bad \xFF bytes".dup.force_encoding(Encoding::BINARY), turn_id: "t3" }
    session.messages << { role: "assistant", content: "ok", tool_calls: [{ id: "c2", name: "read", arguments: { "path" => "x" } }],
                          kind: :note, meta: { nested: { deep: [1, 2.25, nil] } }, turn_id: "t3" }
    session.messages.first[:content] = "You are chi.\nModel: n"
    expect_pinned("appended.json", saved_bytes(session))
  end

  describe "the save-shape counter (save_shape records)" do
    let(:log) { File.join(tmpdir, "chi.log") }
    let(:sid) { id[0, 8] }

    before { Samagotchi::Log.configure(path: log, level: :info) }

    def shapes
      return [] unless File.exist?(log)

      records = File.open(log) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.event == "save_shape" } }
      records.map { |r| [r.sid, r.fields.except("ms")] }
    end

    def save(session) = session.save(state_dir: tmpdir, now: now)

    it "records each save's shape against the last saved messages, the first against the file it was read from" do
      session = loaded
      save(session)
      session.messages << { role: "user", content: "more" } << { role: "assistant", content: "ok" }
      save(session)
      session.messages[0] = session.messages[0].merge(content: "a new head")
      session.messages << { role: "user", content: "again" }
      save(session)
      session.messages[3][:content] = "edited in place"
      save(session)
      session.messages.pop(2)
      save(session)

      expect(shapes).to eq([
        [sid, { "shape" => "same", "saved" => "7", "count" => "7" }],
        [sid, { "shape" => "append", "added" => "2", "saved" => "7", "count" => "9" }],
        [sid, { "shape" => "head", "added" => "1", "saved" => "9", "count" => "10" }],
        [sid, { "shape" => "rewrite", "at" => "3", "saved" => "10", "count" => "10" }],
        [sid, { "shape" => "rewrite", "at" => "8", "saved" => "10", "count" => "8" }]
      ])
      expect(File.read(log)).to match(/ sid=#{sid} save_shape shape=same saved=7 count=7 ms=[\d.]+$/)
    end

    it "says new for a new session's first save, and compares what is written: a running turn's checkpoint" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "hi" }
      session.save(state_dir: tmpdir, now: now)
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.turn_checkpoint = { messages: session.messages + [{ role: "user", content: "task" }],
                                  marker: Samagotchi::InterruptedTurn.new(id: "t1", iteration: 1) }
      session.save(state_dir: tmpdir, now: now)

      expect(shapes.map(&:last)).to eq([{ "shape" => "new", "count" => "1" },
                                        { "shape" => "append", "added" => "1", "saved" => "1", "count" => "2" }])
    end

    it "keeps the last saved messages when a save fails or is skipped, and records neither" do
      session = loaded
      session.messages << { role: "user", content: "more" }
      allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::ENOSPC)
      expect { save(session) }.to raise_error(Errno::ENOSPC)
      allow(Samagotchi::AtomicFile).to receive(:write).and_call_original
      save(session)
      File.delete(Samagotchi::Session.session_file(id, state_dir: tmpdir))
      save(session)

      expect(shapes.map(&:last)).to eq([{ "shape" => "append", "added" => "1", "saved" => "7", "count" => "8" }])
    end

    it "measures nothing when the log leaves info records out" do
      Samagotchi::Log.configure(path: log, level: :warn)
      session = loaded
      allow(JSON).to receive(:generate).and_call_original
      save(session)
      expect(JSON).not_to have_received(:generate)
      expect(shapes).to eq([])
      expect(File.binread(Samagotchi::Session.session_file(id, state_dir: tmpdir))).to eq(pinned("resaved.json"))
    end
  end
end
