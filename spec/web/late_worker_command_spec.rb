# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "rack/mock"
require "tmpdir"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/starting_marker"
require_relative "../support/worker_links"

# A command (and an edit of what the model is sent) whose worker isn't there
# yet: neither is queued, so chi web waits for the worker and, when it is still
# not there, says so. The session files, the owner lock and SessionManager are
# the real ones; only the spawn is stubbed.
RSpec.describe Samagotchi::Web::App, "a command while its worker starts or leaves" do
  include WorkerLinks

  let(:state_dir) { Dir.mktmpdir("web-late-worker") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: state_dir).tap { |s| s.save(state_dir: state_dir) }
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  let(:accepted) { Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted","command_id":"c1"}') }
  let(:bridge) { instance_double(Samagotchi::BridgeClient, post_command: accepted, post_edits: accepted) }
  let(:live) { live_link(Samagotchi::WorkerSidecar.new(port: 4100, secret: "5e" * 32)) }

  before { allow(Process).to receive(:spawn).and_return(50_005) }

  after do
    @lock&.release
    FileUtils.rm_rf(state_dir)
  end

  def app(**options)
    @app ||= described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, **options).tap do |app|
      allow(app).to receive(:link_client) { |_id, link| bridge if link.live? }
    end
  end

  def post(path = "command", body = { line: "/model x", client_id: "web:1" })
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/#{path}", "HTTP_HOST" => "127.0.0.1", method: "POST", input: JSON.generate(body))
    status, _headers, resp = app.call(env)
    [status, JSON.parse(resp.first)]
  end

  # A worker holds the lock and has written no sidecar: Starting.
  def worker_holds_the_lock = @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")

  def not_live(detail) = [503, { "error" => "not_live", "detail" => detail }]

  # WorkerLink.await for a worker whose Bridge comes up +after+ seconds.
  def bridge_up(after:)
    allow(Samagotchi::WorkerLink).to receive(:await) do |_id, timeout:, **|
      timeout >= after ? live : Samagotchi::WorkerLink::Starting.new(owner: nil)
    end
  end

  { "a command" => ["command", { line: "/model x" }, :post_command, "the command was not run"],
    "an edit" => ["edits", { ops: [] }, :post_edits, "the edit was not made"] }.each do |what, (path, body, call, refused)|
    it "runs #{what} once a worker that needs 7 s is up" do
      worker_holds_the_lock
      bridge_up(after: 7)

      expect(post(path, body)).to eq([202, { "status" => "accepted", "command_id" => "c1" }])
      expect(bridge).to have_received(call).once
    end

    it "says the worker is still starting when #{what} waited in vain" do
      worker_holds_the_lock
      app(bridge_wait_timeout: 0.05)

      expect(post(path, body))
        .to eq(not_live("#{refused}, try again in a moment: the worker for session #{session.id} is still starting"))
      expect(bridge).not_to have_received(call)
      expect(Process).not_to have_received(:spawn)
    end

    it "says at once that the worker is still stopping, and starts none, when #{what} finds it leaving" do
      worker_holds_the_lock.mark_leaving(wait: 20)
      # An hour's wait: only the leaving link ends it.
      app(bridge_wait_timeout: 3600)

      expect(post(path, body))
        .to eq(not_live("#{refused}, try again in a moment: the worker for session #{session.id} is still stopping"))
      expect(bridge).not_to have_received(call)
      expect(Process).not_to have_received(:spawn)
    end
  end

  # An earlier try with that id may still wait for the same worker, or have
  # reached it: only a command nobody can send twice is told as not run.
  it "doesn't say that a command with the page's id was not run: late, timed out, dropped or failed there" do
    sent = { line: "/model x", client_id: "web:1", send_id: SecureRandom.uuid }
    unknown = "it isn't known whether the command ran (sent again unchanged, it won't run twice)"
    worker_holds_the_lock
    app(bridge_wait_timeout: 0.05)
    expect(post("command", sent))
      .to eq(not_live("#{unknown}, try again in a moment: the worker for session #{session.id} is still starting"))
    # A private one's worker isn't told the id.
    expect(post("command", sent.merge(held: true)).last["detail"]).to start_with("the command was not run, ")

    allow(app).to receive(:live_bridge_client).and_return(bridge)
    timed_out = [504, { "error" => "worker_timeout", "detail" => "the session's worker did not answer, so #{unknown}" }]
    allow(bridge).to receive(:post_command).and_raise(Errno::ETIMEDOUT)
    expect(post("command", sent)).to eq(timed_out)
    allow(bridge).to receive(:post_command).and_return(Samagotchi::BridgeClient::Response.new(status: 408, body: "{}"))
    expect(post("command", sent)).to eq(timed_out)
    allow(bridge).to receive(:post_command).and_return(Samagotchi::BridgeClient::Response.new(status: 500, body: ""))
    expect(post("command", sent).last["detail"]).to eq("#{unknown}: the session's worker answered 500")
  end

  it "says still starting for a worker just spawned that has no lock yet" do
    # Its starter's marker (this process stands in for the starter).
    Samagotchi::StartingMarker.mark(session.id, state_dir: state_dir)
    app(bridge_wait_timeout: 0.05)

    expect(post).to match(not_live(end_with("the worker for session #{session.id} is still starting")))
    expect(Process).not_to have_received(:spawn)
  end

  it "says no live worker when the one it started died" do
    dead = Process.wait(fork { exit!(0) })
    allow(Process).to receive(:spawn).and_return(dead)
    app(bridge_wait_timeout: 0.05)

    expect(post).to eq(not_live("the command was not run: no live worker for session #{session.id}"))
  end

  # A Stop pressed while it waits: the starter's marker is still fresh.
  it "invites no retry when the session was stopped during the wait" do
    Samagotchi::StartingMarker.mark(session.id, state_dir: state_dir)
    allow(Samagotchi::WorkerLink).to receive(:await) do
      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      none_link
    end
    expect(post).to eq(not_live("the command was not run: no live worker for session #{session.id}"))

    Samagotchi::Session.clear_stopped(session.id, state_dir: state_dir)
    worker_holds_the_lock
    allow(Samagotchi::WorkerLink).to receive(:await) do
      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      @lock.mark_leaving(wait: 20)
      Samagotchi::WorkerLink::Leaving.new(owner: nil)
    end
    expect(post).to eq(not_live("the command was not run: the worker for session #{session.id} is still stopping"))
  end

  it "sends to a worker that came up just after the wait" do
    worker_holds_the_lock
    allow(Samagotchi::WorkerLink).to receive(:await) do
      Samagotchi::WorkerSidecar.new(port: 4100, pid: Process.pid, secret: "5e" * 32, protocol: Samagotchi::WorkerLink::PROTOCOL,
                                    version: Samagotchi::VERSION).write(session_dir)
      Samagotchi::WorkerLink::Starting.new(owner: nil)
    end

    expect(post.first).to eq(202)
    expect(bridge).to have_received(:post_command).once
  end

  it "names chi home doctor for a worker that holds the session and never came up" do
    worker_holds_the_lock
    stuck = Samagotchi::WorkerLink::Starting.new(owner: Samagotchi::OwnerLock.owner(session_dir), stuck: true)
    allow(app).to receive(:worker_link).and_return(stuck)
    allow(app).to receive(:await_worker_link).and_return(stuck)

    expect(post).to eq(not_live("the command was not run: #{format(Samagotchi::LaunchMode::BRIDGE_LATE, session.id)}"))
  end

  # The input file takes a message whose worker is late, so it waits less.
  it "gives a message 5 s, then its input file" do
    worker_holds_the_lock
    bridge_up(after: 7)

    expect(post("turn", { prompt: "hi" })).to match([202, include("via" => "file")])
  end
end
