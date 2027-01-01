# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/session_continue"
require "samagotchi/session_retention"
require "samagotchi/session_stats"
require "samagotchi/turn_excerpts"
require "samagotchi/memory_usage"
require "samagotchi/bundle_command/try/trace"

# Split sessions (session.split_messages: <id>/messages-<gen>.jsonl beside
# <id>.json) through the paths that read, carry or remove a session: a
# continue, a delete, the retention sweep, the empty check and the readers
# that parse a session file themselves.
RSpec.describe "Split sessions through chi's paths" do
  let(:tmp) { Dir.mktmpdir("session-split-paths") }
  let(:state_dir) { Samagotchi::Session.default_state_dir }
  let(:manager) { Samagotchi::SessionManager }

  around do |example|
    with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1", "XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
  end

  after { FileUtils.rm_rf(tmp) }

  def head = { role: "system", content: "You are chi." }

  def saved(messages, now: Time.now, **attrs)
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmp,
                                              messages: messages, test_run: false)
    attrs.each { |key, value| session.public_send(:"#{key}=", value) }
    session.save(state_dir: state_dir, now: now)
    session
  end

  def generations(id) = Dir.glob(File.join(Samagotchi::Session.session_dir(id, state_dir: state_dir), "messages-*.jsonl"))
  def metadata(id) = JSON.parse(File.read(Samagotchi::Session.session_file(id, state_dir: state_dir)))

  it "continues a split session: the new link saves its own log, the previous link's stays as it was" do
    allow(manager).to receive(:spawn_worker_for_session) do |session, state_dir:, **|
      Samagotchi::StartingMarker.clear(session.id, state_dir: state_dir)
    end
    source = saved([head, { role: "user", content: "hi" }, { role: "model", content: "hello" }])
    before = generations(source.id).to_h { |file| [file, File.binread(file)] }

    link = Samagotchi::SessionContinue.run(source.id, state_dir: state_dir, recap_wait: 0, archive_wait: 0)

    expect(generations(source.id).to_h { |file| [file, File.binread(file)] }).to eq(before)
    expect(metadata(link.id)).to have_key("messages_log")
    expect(metadata(link.id)).not_to have_key("messages")
    expect(generations(link.id).size).to eq(1)
    expect(Samagotchi::Session.load(link.id, state_dir: state_dir).messages.size)
      .to eq(metadata(link.id)["messages_log"]["count"])
  end

  it "deletes a split session's messages with its folder" do
    session = saved([head, { role: "user", content: "hi" }])
    manager.delete_session(session.id, state_dir: state_dir)
    expect([File.exist?(Samagotchi::Session.session_file(session.id, state_dir: state_dir)), generations(session.id)])
      .to eq([false, []])
  end

  it "prunes an expired split session (retention) with its messages" do
    old = saved([head, { role: "user", content: "hi" }], now: Time.now - (30 * 86_400))
    kept = saved([head, { role: "user", content: "hi" }])
    Samagotchi::SessionRetention.prune(state_dir: state_dir, days: 14, max_count: 500)
    expect([Samagotchi::Session.exist?(old.id, state_dir: state_dir), generations(old.id)]).to eq([false, []])
    expect(Samagotchi::Session.exist?(kept.id, state_dir: state_dir)).to be(true)
  end

  it "judges a split session empty by its messages: the head alone is, a conversation isn't" do
    empty = saved([head])
    # No user message, so no first_preview: only the messages say it isn't empty.
    talked = saved([head, { role: "model", content: "hello" }])
    expect(Samagotchi::Session.load(talked.id, state_dir: state_dir)).to have_attributes(first_preview: "", last_prompt: "")
    expect(manager.empty_session?(empty.id, state_dir: state_dir, default_model: "gemma4")).to be(true)
    expect(manager.empty_session?(talked.id, state_dir: state_dir, default_model: "gemma4")).to be(false)
  end

  describe "the readers that parse a session file themselves" do
    let(:at) { "2026-12-05T10:00:00.000+00:00" }
    let(:session) do
      saved([head,
             { role: "user", content: "go", turn_id: "t1", kind: Samagotchi::Speaker::INPUT_KIND, at: at },
             { role: "model", content: "", tool_calls: [{ id: "c1", name: "execute", arguments: { "command" => "ls" } }] },
             { role: "tool_response", content: "[execute]\nexit: 1\nboom", tool_call_id: "c1" },
             { role: "model", content: "done" }])
    end

    before do
      dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      File.write(File.join(dir, "analytics.json"), JSON.generate(
        "turn_records" => [{ "id" => "t1", "status" => "completed", "started_at" => at }],
        "tool_records" => [{ "id" => "t1:1:1", "turn_id" => "t1", "iteration" => 1, "call_index" => 1,
                             "tool" => "execute", "status" => "error" }]
      ))
    end

    it "TurnExcerpts reads the turn's calls" do
      result = Samagotchi::TurnExcerpts.read([[session.id, "t1"]])
      expect([result.excerpts.map(&:turn_id), result.unreadable]).to eq([["t1"], 0])
      expect(result.excerpts.first.calls).not_to be_empty
    end

    it "SessionStats counts the owner's lines" do
      lines, _steers, unreadable = Samagotchi::SessionStats.message_counts(session.id, Time.iso8601(at) - 60)
      expect([lines, unreadable]).to eq([1, 0])
      expect(Samagotchi::SessionMessages.read(Samagotchi::Session.session_file(session.id)).size).to eq(5)
    end

    it "chi bundle try's trace reads the calls" do
      trace = Samagotchi::BundleCommand::Try::TraceReader.new(state_home: File.join(tmp, "state"), session_id: session.id)
                                                         .read(exit_code: 0, answer: "done", stderr: "", sandbox: nil)
      expect(trace.tools.map { |row| row[:name] }).to eq(["execute"])
    end

    it "MemoryUsage reads the messages" do
      sessions, unreadable = Samagotchi::MemoryUsage.load_sessions(state_dir: state_dir)
      expect([sessions.map { |s| s.messages.size }, unreadable]).to eq([[5], 0])
    end
  end
end
