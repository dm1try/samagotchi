# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session"

RSpec.describe "Session file bytes (SessionMessages)" do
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
end
