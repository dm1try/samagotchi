# frozen_string_literal: true

require "tmpdir"
require "samagotchi/log_line"
require "samagotchi/reply_wait"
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
# on disk before its save_shape record. #start_and_kill_at is the exception: the worker
# kills itself as a method begins (spec/support/kill_at.rb), on the thread that saves.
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

  def say(text, delivery: "queue")
    expect(manager.deliver_turn(@session.id, prompt: text, client_id: "cli:send", delivery: delivery).status).to eq(:accepted)
  end

  # Starts the session with a worker that kills itself as +at+ begins
  # (KILL_AT); the workers after it run as always.
  def start_and_kill_at(at)
    spoil_workers(1, "KILL_AT=#{at}")
    server.answer("PONG")
    start
  end

  # The next +count+ workers get +env+ (spec/support/kill_at.rb).
  def spoil_workers(count, env)
    allow(manager).to receive(:worker_command).and_wrap_original do |original, *args, **options|
      ruby, *rest = original.call(*args, **options)
      next [ruby, *rest] if (count -= 1).negative?

      ["/usr/bin/env", env, ruby, "-r", File.expand_path("support/kill_at.rb", __dir__), *rest]
    end
  end

  # Starts the session with +count+ workers that crash as +at+ begins.
  def start_and_crash_at(at, count: 1)
    spoil_workers(count, "RAISE_AT=#{at}")
    server.answer("PONG")
    start
  end

  def wait_for_first
    Samagotchi::ReplyWait.call(@session.id, state_dir: Samagotchi::Session.default_state_dir, cursor: nil, timeout: 30,
                                            poll_interval: 0.01, turn: @session.first_turn_id, queued: true)
  end

  # How often the model was asked with +text+ as the last message.
  def asked(text) = server.requests.count { |r| r.path == FakeProviderServer::CHAT_PATH && r.json["messages"].last["content"].to_s.include?(text) }

  # +count+ workers crashed by now, none runs, and the session shows why.
  # +messages+: the user's and the model's in the conversation.
  def expect_crashed(count, messages: [])
    wait_for("#{count} crashed workers", timeout: 30) { records.count { |r| r.event == "crashed" } == count }
    wait_for("the worker to be gone", timeout: 30) { manager.session_owner(@session.id).nil? }
    session = Samagotchi::Session.load(@session.id)
    expect(session).to have_attributes(status: "error", last_prompt: "planted crash")
    spoken = session.messages.select { |message| %w[user model].include?(message[:role]) }
    expect(spoken.map { |message| message[:content] }).to eq(messages)
    expect(Samagotchi::SessionRow.summary_text(session)).to eq("planted crash")
  end

  # The first worker killed itself; +claimed+: the messages it had taken.
  def expect_killed(claimed:)
    pid = wait_for("the first worker's start", timeout: 30) { records.find { |r| r.tag == "worker" && r.event == "start" }&.pid }
    wait_for("worker #{pid} to be gone", timeout: 30) { process_gone?(pid) }
    killed << pid
    files = Samagotchi::SessionInbox.claimed_input_files(Samagotchi::Session.session_dir(@session.id))
    expect(files.map { |file| Samagotchi::SessionInbox.read_input(file).prompt }).to eq(claimed)
  end

  # #start_and_kill_at with a second turn that runs a command until +text+ is
  # there to merge.
  def steer_the_second_turn(text, kill_at:)
    server.enqueue_chat("PONG")
    server.enqueue_chat("", tools: [["c1", "execute", { command: "for i in $(seq 400); do [ -e go ] && break; sleep 0.05; done" }]])
    start_and_kill_at(kill_at)
    expect_conversation("first", "PONG")
    say("second")
    wait_for("the second turn's command", timeout: 30) { records.any? { |r| r.fields["finish_reason"] == "tool_calls" } }
    say(text, delivery: nil)
    File.write(File.join(dir, "go"), "")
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

  def session_dir = Samagotchi::Session.session_dir(@session.id)
  def waiting_inputs = Samagotchi::SessionInbox.find_new_input_files(session_dir)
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

  it "runs a new session's first prompt after a kill before its first save", proves: %i[turn_ends one_worker] do
    start_and_kill_at("Samagotchi::TurnCheckpoint#begin_turn@1")
    expect_killed(claimed: [])
    say("second")
    expect_conversation("first", "PONG", "second", "PONG")
  end

  it "runs a message once after a kill between its claim and its turn's first save", proves: %i[turn_ends message_taken] do
    start_and_kill_at("Samagotchi::TurnCheckpoint#begin_turn@2")
    expect_conversation("first", "PONG")
    say("second")
    expect_killed(claimed: ["second"])
    say("third")
    expect_conversation("first", "PONG", "second", "PONG", "third", "PONG")
  end

  it "runs a message by itself after a kill between its claim and the save of the turn it was to join",
     proves: %i[turn_ends message_taken] do
    steer_the_second_turn("steer", kill_at: "Samagotchi::Worker::TurnDrainPart#merged_line@1")
    expect_killed(claimed: %w[second steer])
    say("third")
    expect_conversation("first", "PONG", "second", /cancelled \(worker-stopped\)/, "steer", "PONG", "third", "PONG")
  end

  it "keeps a merged message in the turn it joined, once, after a kill right after that save", proves: %i[turn_ends message_taken] do
    steer_the_second_turn("steer", kill_at: "Samagotchi::SessionInbox#mark_merged@1")
    expect_killed(claimed: %w[second steer])
    say("third")
    expect_conversation("first", "PONG", "second", "", /execute/, "steer", /cancelled \(worker-stopped\)/, "third", "PONG")
  end

  it "keeps a new session's first prompt while its workers crash as they start, and runs it once when one starts",
     proves: %i[turn_ends message_taken] do
    spoil_workers(2, "RAISE_AT=Samagotchi::Worker#build_engine@1")
    server.answer("PONG")
    start
    expect_crashed(1)
    manager.resume_session(@session.id)
    expect_crashed(2)
    sleep 1 # sleep-ok: time for a third worker nobody asked for
    expect_crashed(2)
    manager.resume_session(@session.id)
    expect_conversation("first", "PONG")
    say("second")
    expect_conversation("first", "PONG", "second", "PONG")
  end

  # A first prompt runs at most once, wherever its worker crashed. Before the
  # taking: the example above.
  describe "a first prompt whose worker crashed after taking it" do
    let(:between) { "Samagotchi::Worker::SendersPart#user_input@1" }

    it "runs once at the next start when its turn had not begun, before what was sent since",
       proves: %i[turn_ends message_taken] do
      start_and_crash_at(between)
      # A wait that runs as the worker crashes (chi send --new --wait).
      expect(wait_for_first).to have_attributes(status: :error, text: "planted crash", message_kept: true)
      expect_crashed(1)
      expect(asked("first")).to eq(0)
      say("second")
      expect_conversation("first", "PONG", "second", "PONG")
      expect(asked("first")).to eq(1)
      expect(Samagotchi::SessionInbox.reply_for(session_dir, @session.first_turn_id)).to be_a(String)
    end

    it "is dropped when its next worker crashes on it too", proves: %i[message_taken] do
      start_and_crash_at(between, count: 2)
      expect_crashed(1)
      manager.resume_session(@session.id)
      expect_crashed(2)
      expect(wait_for_first).to have_attributes(status: :error, text: "planted crash", message_kept: nil)
      say("second")
      expect_conversation("second", "PONG")
      expect(asked("first")).to eq(0)
    end

    it "never runs again when its turn was over", proves: %i[turn_ends message_taken] do
      start_and_crash_at("Samagotchi::Worker::ChildSidePart#settle_child_reports@1")
      expect_crashed(1, messages: %w[first PONG])
      say("second")
      expect_conversation("first", "PONG", "second", "PONG")
      expect(asked("first")).to eq(1)
    end

    # The failed turn is rolled back: only its note is in the conversation.
    it "never runs again when its turn had failed", proves: %i[turn_ends message_taken] do
      server.enqueue(FakeProviderServer::CHAT_PATH, status: 400, json: { error: { message: "bad" } })
      start_and_crash_at("Samagotchi::Worker::ChildSidePart#settle_child_reports@1")
      expect_crashed(1)
      expect(waiting_inputs).to be_empty
      say("second")
      expect_conversation(/the previous turn failed/, "second", "PONG")
      expect(asked("first")).to eq(1)
    end
  end

  # From its first line on an error is the turn's: recorded as failed, no crash.
  it "ends a first prompt's turn that fails as it begins, and never runs it again", proves: %i[message_taken one_worker] do
    start_and_crash_at("Samagotchi::Worker::MailPart#peer_turn_started@1")
    eventually(timeout: 30) { expect(Samagotchi::Session.load(@session.id).last_turn).to have_attributes(outcome: "failed") }
    manager.restart_session(@session.id, wait: 30)
    say("second")
    expect_conversation(/the previous turn failed/, "second", "PONG")
    expect(asked("first")).to eq(0)
    expect(records.map(&:event)).not_to include("crashed")
  end
end
