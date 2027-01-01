# frozen_string_literal: true

require "json"
require "rack/mock"
require "securerandom"
require "tmpdir"
require "samagotchi/reply_wait"
require "samagotchi/session_manager"
require "samagotchi/web/app"
require "support/fake_provider_server"

# A line the page sends again with its id (send_id), through chi web's routes
# to real workers, with a fake model: it runs once, and the answer says what
# became of it.
RSpec.describe "a line sent again with its id" do
  let(:dir) { Dir.mktmpdir("sent-again") }
  let(:server) { FakeProviderServer.start }
  let(:manager) { Samagotchi::SessionManager }
  let(:app) { Samagotchi::Web::App.new }
  let(:id) { SecureRandom.uuid }

  around do |example|
    write_chat_host(dir, server)
    server.answer("PONG")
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

  before do
    @session = spawn_session_for_spec(prompt: "first", working_directory: dir, model_name: "spec-model")
    idle(1)
  end

  after { manager.stop_session(@session.id, wait: 30) }

  def request(path, body)
    env = Rack::MockRequest.env_for("/api/sessions/#{@session.id}/#{path}", "HTTP_HOST" => "127.0.0.1", method: "POST",
                                                                            input: JSON.generate(body))
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.join)]
  end

  def turn(prompt, id: self.id, **) = request("turn", { prompt: prompt, client_id: "web:1", send_id: id, ** })
  def command(line, id: self.id, **) = request("command", { line: line, client_id: "web:1", send_id: id, ** })
  def known(state, **) = match([202, include({ "known" => true, "state" => state }.merge(**))])
  def session = Samagotchi::Session.load(@session.id)
  def session_dir = Samagotchi::Session.session_dir(@session.id)

  def asked(text) = server.requests.count { |r| r.path == FakeProviderServer::CHAT_PATH && r.json["messages"].last["content"].to_s.include?(text) }

  # The session is idle after +turns+ answers.
  def idle(turns)
    eventually(timeout: 30) do
      expect(session).to have_attributes(status: "idle", interrupted_turn: nil)
      expect(session.messages.count { |m| m[:content] == "PONG" }).to eq(turns)
    end
  end

  def queued_rows
    env = Rack::MockRequest.env_for("/api/sessions/#{@session.id}", "HTTP_HOST" => "127.0.0.1")
    Array(JSON.parse(app.call(env)[2].join)["replay"]).select { |event| event["type"] == "turn_enqueued" }
  end

  def new_worker
    manager.stop_session(@session.id, wait: 30)
    manager.resume_session(@session.id)
    wait_for("the next worker", timeout: 30) { Samagotchi::WorkerLink.resolve(session_dir, unlink: false).live? }
  end

  # The session's next +count+ workers crash as a message is taken, before its
  # turn begins (spec/support/kill_at.rb).
  def crash_workers(count)
    manager.stop_session(@session.id, wait: 30)
    allow(manager).to receive(:worker_command).and_wrap_original do |original, *args, **options|
      ruby, *rest = original.call(*args, **options)
      next [ruby, *rest] if (count -= 1).negative?

      ["/usr/bin/env", "RAISE_AT=Samagotchi::Worker::SendersPart#user_input@1", ruby, "-r", File.expand_path("support/kill_at.rb", __dir__), *rest]
    end
  end

  def crashed = wait_for("the crash", timeout: 30) { session.last_prompt == "planted crash" && manager.session_owner(@session.id).nil? }

  def runs = File.exist?(File.join(dir, "ran")) ? File.readlines(File.join(dir, "ran")).size : 0

  it "runs a message once: in the same worker, in the next one, after another turn; and refuses other words" do
    expect(turn("line A")).to match([202, hash_excluding("known")])
    idle(2)
    eventually(timeout: 30) { expect(turn("line A")).to known("done") }
    turn("line B", id: SecureRandom.uuid)
    idle(3)
    new_worker
    expect(turn("line A")).to known("done")
    expect(turn("line A, edited")).to match([409, include("error" => "enqueued_id_conflict")])
    expect(queued_rows).to be_empty
    expect(asked("line A")).to eq(1)
  end

  it "knows a stopped turn after another one and a worker change, and ends a wait for it" do
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    ack = turn("line A").last
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
    expect(turn("line A")).to known("running")
    request("cancel", {})
    server.release
    wait_for("the turn's end", timeout: 30) { session.last_turn&.outcome == "canceled" }
    turn("line B", id: SecureRandom.uuid)
    idle(2)
    new_worker
    expect(turn("line A")).to known("done")
    expect(asked("line A")).to eq(1)

    dir = session_dir
    expect(Samagotchi::ReplyWait.known_turn?(session, session_dir: dir, turn: ack["enqueued_id"])).to be(true)
    result = Samagotchi::ReplyWait.call(@session.id, state_dir: Samagotchi::Session.default_state_dir, cursor: nil, timeout: 10,
                                                     poll_interval: 0.01, turn: ack["enqueued_id"], queued: true)
    expect(result.status).to eq(:no_reply)
  end

  it "says that a taken back message and one whose turn failed didn't run, and doesn't run them" do
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    turn("holds", id: SecureRandom.uuid)
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
    ack = turn("line Q", delivery: "queue").last
    expect(turn("line Q", delivery: "queue")).to known("queued")
    expect(queued_rows.size).to eq(1)
    expect(request("turn/#{ack["enqueued_id"]}/dequeue", {}).first).to eq(200)
    expect(turn("line Q", delivery: "queue")).to known("removed")
    request("cancel", {})
    server.release
    wait_for("the turn's end", timeout: 30) { session.last_turn&.outcome == "canceled" }

    failing = SecureRandom.uuid
    server.enqueue(FakeProviderServer::CHAT_PATH, status: 400, json: { error: { message: "bad" } })
    turn("line F", id: failing)
    wait_for("the failed turn", timeout: 30) { session.last_turn&.outcome == "failed" }
    turn("line B", id: SecureRandom.uuid)
    idle(2)
    eventually(timeout: 30) { expect(turn("line F", id: failing)).to known("failed") }
    new_worker
    expect(turn("line F", id: failing)).to known("failed")
    expect(turn("line Q", delivery: "queue")).to known("removed")
    expect([asked("line F"), asked("line Q")]).to eq([1, 0])
  end

  it "runs a message once whose worker crashed before its turn: it waits, and the line sent again starts the worker" do
    crash_workers(1)
    expect(turn("line A").first).to eq(202)
    crashed
    expect(turn("line A", resend: true)).to known("queued")
    idle(2)
    eventually(timeout: 30) { expect(turn("line A")).to known("done") }
    expect(asked("line A")).to eq(1)
  end

  it "says that a message dropped after two crashes failed, and runs the line under a new id" do
    crash_workers(2)
    turn("line A")
    crashed
    expect(turn("line A", resend: true)).to known("queued")
    wait_for("the second crash", timeout: 30) { Dir.glob("input/*.json*", base: session_dir).empty? && manager.session_owner(@session.id).nil? }
    expect(turn("line A", resend: true)).to known("failed")
    expect(turn("line A")).to known("failed")
    expect([asked("line A"), queued_rows]).to eq([0, []])
    expect(turn("line A", id: SecureRandom.uuid)).to match([202, hash_excluding("known")])
    idle(2)
    expect(asked("line A")).to eq(1)
  end

  it "runs a command once, also in the next worker and through /turn, and says how it ended" do
    expect(command("!echo x >> ran").first).to eq(202)
    wait_for("the command", timeout: 30) { runs == 1 }
    eventually(timeout: 30) { expect(command("!echo x >> ran")).to known("done", "outcome" => "completed") }
    expect(turn("!echo x >> ran")).to known("done")
    new_worker
    expect(command("!echo x >> ran")).to known("done", "outcome" => "completed")
    expect(turn("!echo x >> ran")).to known("done")
    expect(command("!echo y >> ran")).to match([409, include("error" => "enqueued_id_conflict")])
    # An anytime command, which runs beside the loop.
    help = SecureRandom.uuid
    command("/help", id: help)
    eventually(timeout: 30) { expect(command("/help", id: help)).to known("done") }
    expect(runs).to eq(1)
  end

  it "answers a queued and a running command, and says so when its worker died in it" do
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    turn("holds", id: SecureRandom.uuid)
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
    first = command("!echo x >> ran; sleep 60").last
    expect(command("!echo x >> ran; sleep 60")).to known("queued", "command_id" => first["command_id"])
    server.release
    wait_for("the command", timeout: 30) { runs == 1 }
    expect(command("!echo x >> ran; sleep 60")).to known("running", "command_id" => first["command_id"])
    pid = manager.session_owner(@session.id).pid
    Process.kill("KILL", pid)
    wait_for("worker #{pid} to be gone", timeout: 30) { process_gone?(pid) }
    expect(command("!echo x >> ran; sleep 60")).to known("unknown")
    new_worker
    expect(command("!echo x >> ran; sleep 60")).to known("unknown")
    expect(runs).to eq(1)
  end

  it "lets a dropped command come again with its id" do
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    turn("holds", id: SecureRandom.uuid)
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
    command("!echo x >> ran")
    request("cancel", {})
    server.release
    wait_for("the turn's end", timeout: 30) { session.last_turn&.outcome == "canceled" }
    eventually(timeout: 30) do
      answer = command("!echo x >> ran").last
      expect(answer).not_to include("state" => "queued")
    end
    wait_for("the command", timeout: 30) { runs == 1 }
    new_worker
    expect(command("!echo x >> ran")).to known("done")
    expect(runs).to eq(1)
  end

  it "wakes nothing for a line it has, and a resend neither a stopped nor an archived session" do
    turn("line A")
    idle(2)
    manager.stop_session(@session.id, wait: 30)
    expect(turn("line A")).to known("done")
    other = SecureRandom.uuid
    expect(turn("line N", id: other, resend: true)).to match([409, include("error" => "session_stopped")])
    expect(command("!echo x >> ran", id: SecureRandom.uuid, resend: true)).to match([409, include("error" => "session_stopped")])
    expect(manager.session_owner(@session.id)).to be_nil
    expect(session.status).to eq("stopped")
    manager.archive_session(@session.id)
    expect(turn("line A")).to known("done")
    expect(turn("line N", id: other, resend: true).first).to eq(409)
    # The person's own Enter goes in, with the same id.
    expect(turn("line N", id: other)).to match([202, hash_excluding("known")])
    idle(3)
  end

  it "says that a message waits in a stopped or an archived session when the page sends it again, and starts nothing" do
    server.enqueue_chat("part", finish_reason: nil, hold: true)
    turn("holds", id: SecureRandom.uuid)
    wait_for("the model to be answering", timeout: 30) { server.holding == 1 }
    turn("line Q", delivery: "queue")
    manager.stop_session(@session.id, wait: 30)
    server.release
    expect(turn("line Q", delivery: "queue", resend: true)).to known("queued", "waits_in" => "stopped")
    # In the moment its worker still leaves, too.
    lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
    lock.mark_leaving(wait: 5)
    expect(turn("line Q", delivery: "queue", resend: true)).to known("queued", "waits_in" => "stopped")
    lock.release
    Samagotchi::Session.clear_stopped(@session.id)
    Samagotchi::ArchiveStore.archive(@session.id, state_dir: Samagotchi::Session.default_state_dir)
    expect(turn("line Q", delivery: "queue", resend: true)).to known("queued", "waits_in" => "archived")
    expect([manager.session_owner(@session.id), asked("line Q")]).to eq([nil, 0])
    # The person's own Enter starts it, and the message runs once.
    answer = turn("line Q", delivery: "queue")
    expect(answer).to known("queued")
    expect(answer.last).not_to include("waits_in")
    wait_for("the queued message's turn", timeout: 30) { asked("line Q") == 1 && session.status == "idle" }
  end

  it "takes one of two deliveries that wait for the same slow worker, and leaves no row" do
    manager.stop_session(@session.id, wait: 30)
    allow(Samagotchi::WorkerLink).to receive(:await).and_wrap_original do |original, *args, **options|
      sleep(0.1) # sleep-ok: a worker that isn't up in time; both requests wait for it
      options[:timeout] == manager::TURN_BRIDGE_WAIT ? Samagotchi::WorkerLink::None.new : original.call(*args, **options)
    end
    slow = Samagotchi::Web::App.new(bridge_wait_timeout: 0)
    allow(slow).to receive(:live_bridge_client) { sleep(0.1) && nil } # sleep-ok: as above
    allow(self).to receive(:app).and_return(slow)
    answers = Array.new(2) { Thread.new { turn("line A") } }.map(&:value)
    expect(answers.map(&:first)).to eq([202, 202])
    idle(2)
    expect(asked("line A")).to eq(1)
    expect(queued_rows).to be_empty
    eventually(timeout: 10) do
      expect(Dir.children(File.join(session_dir, "input")).grep(/json/)).to be_empty
    end
  end

  it "refuses a send_id that is no UUID, on both routes" do
    expect([turn("x", id: "a b"), command("/help", id: 3)]).to all(match([400, include("error" => "bad_send_id")]))
  end
end
