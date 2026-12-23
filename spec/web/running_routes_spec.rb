# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "fileutils"
require "rack/mock"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/bridge_client"
require "samagotchi/bridge"
require "samagotchi/owner_lock"
require "samagotchi/session_manager"
require "samagotchi/worker_sidecar"
require_relative "../support/task_dirs"
require_relative "../support/worker_links"

# chi web's GET /api/sessions/:id/running and POST …/running/stop
# (Web::RunningRoutes): a live worker's answer goes through as it is; with no
# worker the session's tasks come from disk; nothing here starts a worker, and
# a list nobody could read is an error. The rows: spec/running_now_spec.rb.
# Owner only: spec/web/participant_gate_spec.rb, from ROUTES.
RSpec.describe Samagotchi::Web::App, "Running now routes" do
  include TaskDirs
  include WorkerLinks

  around { |example| with_task_dir { |dir| (@work = dir) && example.run } }

  let(:state_dir) { Dir.mktmpdir("web-running") }
  let(:manager) do
    Class.new do
      attr_reader :started

      def initialize = @started = []
      def resume_session(id, **) = (@started << id) && nil
      def session_owner(_id, state_dir: nil) = nil
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end
  let(:app) { described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0) }
  let(:client) { instance_double(Samagotchi::BridgeClient) }
  let(:runtime) { Samagotchi::Tools::TaskRuntime }

  after { FileUtils.rm_rf(state_dir) }

  def call(method, tail, body: nil, id: "s1")
    env = Rack::MockRequest.env_for("/api/sessions/#{id}/#{tail}", "HTTP_HOST" => "127.0.0.1:4567", method: method,
                                                                   input: body && JSON.generate(body))
    status, _headers, out = app.call(env)
    [status, JSON.parse(out.first)]
  end

  def reply(status, body) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

  def with_worker = allow(app).to(receive(:worker_link).and_return(live_link(client: client)))

  # A session whose conversation started +records+, with no worker.
  def saved_session(*records)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: @work).tap do |session|
      session.messages = records.map { |record| { role: "tool_response", content: "[task_create]\ntask_id: #{record.id}\nstatus: running" } }
      session.save(state_dir: state_dir)
    end
  end

  describe "with a live worker" do
    before { with_worker }

    it "passes its list on as it is, with no session file read" do
      list = { "session_id" => "s1", "live" => true, "jobs" => [{ "id" => "turn:t-1", "anything" => 1 }], "other_threads" => ["bridge"] }
      allow(client).to receive(:get_response).with("running").and_return(reply(200, list))
      expect(Samagotchi::Session).not_to receive(:load)

      expect(call("GET", "running")).to eq([200, list])
    end

    it "says why there is no list, and never answers an empty one: an older worker, a slow one, a failed read, one that just went" do
      allow(client).to receive(:get_response).and_return(reply(404, error: "not_found"))
      status, body = call("GET", "running")
      expect([status, body["error"]]).to eq([501, "not_supported"])
      expect(body["detail"]).to include("can't list what is running")

      allow(client).to receive(:get_response).and_return(reply(500, error: "bridge_error", detail: "could not read what is running"))
      status, body = call("GET", "running")
      expect([status, body["error"]]).to eq([502, "bridge_error"])
      expect(body["detail"]).to include("could not read what is running")

      { Errno::ETIMEDOUT => [504, "worker_timeout"], Errno::ECONNREFUSED => [503, "not_live"] }.each do |error, answer|
        allow(client).to receive(:get_response).and_raise(error)
        status, body = call("GET", "running")
        expect([status, body["error"]]).to eq(answer)
        expect(body).not_to have_key("jobs")
      end
    end

    it "relays a stop by the row's id, with the worker's own 202, 409 and 400" do
      { 202 => { "status" => "stop_requested", "id" => "task:t1" }, 409 => { "error" => "not_stoppable", "id" => "task:t1" },
        400 => { "error" => "missing_fields", "detail" => "id required" } }.each do |status, body|
        allow(client).to receive(:stop_running).with("task:t1").and_return(reply(status, body))
        expect(call("POST", "running/stop", body: { id: "task:t1" })).to eq([status, body])
      end

      allow(client).to receive(:stop_running).with(nil).and_return(reply(400, error: "missing_fields"))
      expect(call("POST", "running/stop", body: ["task:t1"]).first).to eq(400)

      allow(client).to receive(:stop_running).with("task:t1").and_return(reply(404, error: "not_found"))
      status, body = call("POST", "running/stop", body: { id: "task:t1" })
      expect([status, body["error"]]).to eq([501, "not_supported"])
      expect(body["detail"]).to include("can't stop what is running")
    end
  end

  describe "with no worker" do
    it "lists the tasks that still run, from disk: no Stop, no dead one, no worker started and nothing written" do
      record, = runtime.create_task("sleep 30 # build")
      gone, = runtime.create_task("sleep 30 # gone")
      runtime.stop_task(gone.id, by: "model")
      runtime.write_record(gone.with(status: "running", pid: 999_999))
      session = saved_session(record, gone)
      files = Dir.glob("{#{@work},#{state_dir}}/**/*.json").to_h { |path| [path, File.read(path)] }

      status, body = call("GET", "running", id: session.id)

      expect(status).to eq(200)
      expect(body).to include("session_id" => session.id, "live" => false, "other_threads" => [])
      expect(body["jobs"]).to contain_exactly(include("id" => "task:#{record.id}", "label" => "sleep 30 # build", "stop" => false,
                                                      "detail" => "task, started by the model; start the session to stop it",
                                                      "pid" => record.pid))
      expect(manager.started).to eq([])
      expect(files.to_h { |path, _text| [path, File.read(path)] }).to eq(files)
    end

    it "stops nothing (503) and starts no worker" do
      record, = runtime.create_task("sleep 30")
      session = saved_session(record)

      status, body = call("POST", "running/stop", body: { id: "task:#{record.id}" }, id: session.id)

      expect([status, body["error"]]).to eq([503, "not_live"])
      expect(Samagotchi::ProcessGroup.leader?(record.pid)).to be(true)
      expect(manager.started).to eq([])
    end

    it "answers 404 for no such session" do
      status, body = call("GET", "running", id: "0123abcd-0000-4000-8000-000000000000")
      expect([status, body["error"]]).to eq([404, "not_found"])
    end
  end

  # The page draws its chip from both: with one of them lacking it, the chip
  # would change with whichever came last.
  it "tells the page of the feature in the session's own payload and in the session cards alike" do
    session = saved_session
    dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
    lock = Samagotchi::OwnerLock.acquire(dir, kind: "worker")
    Samagotchi::WorkerSidecar.new(port: 1, features: Samagotchi::Bridge::FEATURES).write(dir)
    hub = Samagotchi::Web::SessionHub.new(state_dir: state_dir)
    hub.scan
    app = described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub)
    read = lambda do |path|
      JSON.parse(app.call(Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1:4567"))[2].to_a.join)
    end

    shown = read.call("/api/sessions/#{session.id}")["session"]
    card = read.call("/api/sessions").find { |row| row["id"] == session.id }

    expect([shown, card].map { |payload| payload["worker_features"] }).to all(include("running_now"))
  ensure
    hub&.stop
    lock&.release
  end

  # A turn may run there: "live: false" with an empty list would deny it.
  it "answers 503, not a list, while something chi web can't ask holds the session" do
    owner = Samagotchi::OwnerLock::Owner.allocate
    links = [Samagotchi::WorkerLink::Starting.new(owner: owner), Samagotchi::WorkerLink::Leaving.new(owner: owner),
             Samagotchi::WorkerLink::Skew.new(sidecar: nil, owner: owner, reason: :protocol),
             Samagotchi::WorkerLink::None.new(owner: owner)]
    links.each do |link|
      allow(app).to receive(:worker_link).and_return(link)
      status, body = call("GET", "running")
      expect([status, body["error"]]).to eq([503, "not_live"]), link.class.name
    end
  end
end
