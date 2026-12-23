# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "open3"
require "support/bridge_parts"
require "support/task_dirs"
require "support/test_kernel"

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/bridge_client"

# GET /session/:id/running and POST …/running/stop over a real Bridge with a
# real task. What a row holds: spec/running_now_spec.rb.
RSpec.describe Samagotchi::Bridge, "Running now routes" do
  include BridgeParts
  include TaskDirs

  around { |example| with_task_dir { example.run } }

  let(:state_dir) { Dir.mktmpdir("bridge-running") }
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
  let(:runtime) { Samagotchi::Tools::TaskRuntime }
  let(:client) do
    Samagotchi::BridgeClient.new(session_id: "s1", port: @sidecar["port"], secret: @sidecar["secret"], read_timeout: 10)
  end

  before do
    WebMock.allow_net_connect! if defined?(WebMock)
    @bridge = described_class.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: "s1", heartbeat_interval: 0.2)
    @bridge.start
    @sidecar = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir("s1", state_dir: state_dir), "bridge.json")))
  end

  after do
    @bridge.stop
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.remove_entry(state_dir)
  end

  # A real task this conversation started.
  def start_own(command)
    record, = runtime.create_task(command)
    allow(engine).to receive(:messages_checkpoint)
      .and_return([{ role: "tool_response", content: "[task_create]\ntask_id: #{record.id}\nstatus: running" }])
    record
  end

  def read
    response = client.get_response("running")
    [response.status, response.json]
  end

  def stop(id)
    response = client.stop_running(id)
    [response.status, response.json]
  end

  it "names the feature in the sidecar" do
    expect(@sidecar["features"]).to include("running_now")
  end

  it "answers the session's running work, and chi's own threads" do
    record = start_own("sleep 30 # build")

    status, body = read

    expect(status).to eq(200)
    expect(body.keys).to eq(%w[session_id live jobs services other_threads])
    expect(body).to include("session_id" => "s1", "live" => true)
    expect(body["jobs"]).to contain_exactly(include("id" => "task:#{record.id}", "label" => "sleep 30 # build", "state" => "running",
                                                    "detail" => "task, started by the model", "stop" => true, "pid" => record.pid))
    expect(body["other_threads"]).to include("bridge")
  end

  it "answers a bundle's running service, also while another one starts" do
    child = Open3.popen3("cat")
    gate = Thread::Queue.new
    starting = Thread::Queue.new
    services = engine.instance_variable_get(:@services)
    chrome = services.add(Samagotchi::Plugin::Service.new("mcp:chrome") { |svc| svc.process = child.last })
    chrome.value
    slow = services.add(Samagotchi::Plugin::Service.new("mcp:slow") { starting << true; gate.pop })
    start = Thread.new { slow.value }
    starting.pop(timeout: 5)

    status, body = read

    expect(status).to eq(200)
    expect(body["services"]).to contain_exactly(include("id" => "service:mcp:chrome", "label" => "chrome", "pid" => child.last.pid,
                                                        "detail" => "service, started by the mcp bundle", "stop" => false))
  ensure
    gate&.close
    join!(start, "the slow start") if start
    child&.first(3)&.each(&:close)
  end

  it "answers while the event log is held: neither ps nor a file is read under it" do
    start_own("sleep 30")

    status, = engine.event_log.synchronize { read }

    expect(status).to eq(200)
  end

  it "reads as nobody: an open list doesn't keep a worker up, writes no record and changes no task" do
    record = start_own("sleep 30")
    file = "tmp/tasks/#{record.id}/task.json"
    before = [@bridge.last_client_activity_at, File.read(file), File.mtime(file)]
    %i[info warn].each { |level| allow(Samagotchi::Log).to receive(level).and_call_original }

    3.times { read }

    %i[info warn].each { |level| expect(Samagotchi::Log).not_to have_received(level) }
    expect([@bridge.last_client_activity_at, File.read(file), File.mtime(file)]).to eq(before)
  end

  it "answers an error, never an empty list, when it can't read what runs" do
    allow(engine).to receive(:messages_checkpoint).and_raise(IOError, "gone")

    expect(read).to eq([500, { "error" => "bridge_error", "detail" => "could not read what is running" }])
  end

  it "stops a row by its id once and says it is over after that; a stop is a client's activity" do
    record = start_own("sleep 30")
    before = @bridge.last_client_activity_at

    expect(stop("task:#{record.id}")).to eq([202, { "status" => "stop_requested", "id" => "task:#{record.id}" }])
    expect(read.last["jobs"]).to eq([])
    expect(stop("task:#{record.id}")).to eq([409, { "error" => "not_running", "id" => "task:#{record.id}" }])
    expect(runtime.get_record(record.id).first).to have_attributes(status: "stopped", stop_reason: "stopped_by_user")
    expect(@bridge.last_client_activity_at).to be > before
  end

  it "refuses what has no stop, and leaves a task chi can't confirm alone" do
    record = start_own("sleep 30")
    runtime.write_record(record.with(pid_started: nil))

    expect(stop("task:#{record.id}")).to eq([409, { "error" => "not_stoppable", "id" => "task:#{record.id}" }])
    expect(Samagotchi::ProcessGroup.leader?(record.pid)).to be(true)
    expect(stop("step:t-1:6.1")).to eq([409, { "error" => "not_stoppable", "id" => "step:t-1:6.1" }])
    expect(stop("turn:t-1")).to eq([409, { "error" => "not_running", "id" => "turn:t-1" }])
  end

  it "answers 400 without an id, and 500 with the reason when the stop failed" do
    ["{}", '{"id":" "}', '{"id":5}', "[]", "nope"].each do |body|
      expect(@bridge.send(:handle_running_stop, "s1", body)[1..]).to eq([400, { error: "missing_fields", detail: "id required" }]), body
    end

    record = start_own("sleep 30")
    allow(runtime).to receive(:stop_task).with(record.id, by: "user").and_return([nil, "Error: no"])
    expect(stop("task:#{record.id}")).to eq([500, { "error" => "bridge_error", "detail" => "Error: no" }])
    allow(runtime).to receive(:stop_task).and_call_original
  end
end
