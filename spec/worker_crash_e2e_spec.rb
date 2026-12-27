# frozen_string_literal: true

require "tmpdir"
require "samagotchi/log_line"
require "samagotchi/session_manager"
require "samagotchi/worker_link"
require "support/fake_provider_server"
require "support/log_witness"

# Real workers in a row on one session, with a fake model server. Each example
# checks the conversation on disk and, after it, chi's own log: LogWitness's
# rules hold, and those in +proves:+ had something to check.
#
# No worker is killed at an open moment, only while the model's answer is
# held, a question is open, or #expect_conversation has passed: elsewhere a save may be
# on disk before its save_shape record.
RSpec.describe "a worker that is killed, stopped or restarted in the middle of a turn" do
  let(:dir) { Dir.mktmpdir("worker-crash") }
  let(:server) { FakeProviderServer.start }
  let(:log) { File.join(dir, "state", "samagotchi", Samagotchi::LogPath::FILENAME) }
  let(:manager) { Samagotchi::SessionManager }
  let(:killed) { [] }

  around do |example|
    write_chat_host(dir, server)
    FakeProviderServer.without_webmock do
      with_env(isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model")) do
        Samagotchi::Config.reload!
        Samagotchi::Log.reset!
        example.run
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(dir)
    Samagotchi::Config.reload!
    Samagotchi::Log.reset!
  end

  # The folder is gone after the example: a failure prints the log's end.
  after do |example|
    manager.stop_session(@session.id, wait: 30)
    witness = LogWitness.new(log, killed: killed)
    raise witness.to_s if witness.breaks.any? || example.exception

    expect(witness.checked.keys).to include(*example.metadata.fetch(:proves))
  end

  def start
    @session = spawn_session_for_spec(prompt: "first", working_directory: dir, model_name: "spec-model")
  end

  def say(text)
    expect(manager.deliver_turn(@session.id, prompt: text, client_id: "cli:send", delivery: "queue").status).to eq(:accepted)
  end

  def hold_an_answer
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    server.answer("PONG")
    start
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
  end

  def kill_worker
    pid = manager.session_owner(@session.id).pid
    Process.kill("KILL", pid)
    wait_for("worker #{pid} to be gone", timeout: 30) { process_gone?(pid) }
    killed << pid
  end

  def records = File.open(log) { |io| Samagotchi::LogLine.each_record(io).to_a }

  def wait_for_record(event)
    wait_for("a #{event} record", timeout: 30, seen: -> { records.last&.event }) { records.any? { |r| r.event == event } }
  end

  # The conversation on disk (without the system prompt) is +expected+, no turn
  # runs or was cut, and the log has that save.
  def expect_conversation(*expected)
    eventually(timeout: 30) do
      session = Samagotchi::Session.load(@session.id)
      expect(session.messages.drop(1).map { |message| message[:content].to_s }).to match(expected)
      expect(session).to have_attributes(status: "idle", interrupted_turn: nil)
      expect(records.reverse.find { |r| r.event == "save_shape" }&.fields&.fetch("count")).to eq(session.messages.size.to_s)
    end
  end

  it "keeps a queued message over a kill in the middle of an answer",
     proves: %i[turn_ends one_turn message_taken worker_ends one_worker saves_continue] do
    hold_an_answer
    say("second")
    kill_worker
    say("third")
    expect_conversation("first", /cancelled \(worker-stopped\)/, "second", "PONG", "third", "PONG")
  end

  it "drops an open question over a kill, and takes the next message", proves: %i[question_ends turn_ends] do
    server.enqueue_chat("", tools: [["c1", "ask_user_question", { question: "Which?", options: [{ label: "a" }, { label: "b" }] }]])
    server.answer("PONG")
    start
    wait_for_record("question_requested")
    kill_worker
    say("second")
    expect_conversation("first", /cancelled \(worker-stopped\)/, "second", "PONG")
  end

  it "keeps a queued message over a stop, and drops a queued command",
     proves: %i[turn_ends message_taken command_ends worker_ends] do
    hold_an_answer
    say("second")
    client = Samagotchi::WorkerLink.client(@session.id, session_dir: Samagotchi::Session.session_dir(@session.id))
    expect(client.post_command(line: "/thinking low", client_id: "web:x").status).to eq(202)
    wait_for_record("command_queued")
    manager.stop_session(@session.id, wait: 30)
    manager.resume_session(@session.id)
    expect_conversation("first", /part/, /cancelled/, "second", "PONG")
  end

  it "goes on by itself after a TERM, and hands over at a restart",
     proves: %i[turn_ends message_taken worker_ends one_worker] do
    hold_an_answer
    say("second")
    Process.kill("TERM", manager.session_owner(@session.id).pid)
    expect_conversation("first", /part/, /cancelled/, "second", "PONG")
    manager.restart_session(@session.id, wait: 30)
    say("third")
    expect_conversation("first", /part/, /cancelled/, "second", "PONG", "third", "PONG")
  end
end
