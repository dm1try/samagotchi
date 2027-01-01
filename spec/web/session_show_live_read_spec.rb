# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/worker_link"
require_relative "../support/worker_links"

# GET /api/sessions/:id's `live_read`: "ok" when the live worker's snapshot
# came, "none" when no worker owns the session, "failed" when a live worker's
# Bridge answered with no snapshot (the debug log's record says the why and the
# elapsed ms). The page's stage_missing.js reads it, so a running session with
# nothing on its stage is not mistaken for one whose stream replayed the turn's
# end (docs/internals/web-frontend.md, "A running session without a turn").
# No real worker: the snapshot read is stubbed as the other session-show specs
# stub it.
RSpec.describe Samagotchi::Web::App, "the show's live_read" do
  include WorkerLinks

  let(:state_dir) { Dir.mktmpdir }
  let(:log_path) { File.join(state_dir, "chi.log") }

  after { FileUtils.rm_rf(state_dir) }

  def manager
    Class.new do
      def session_owner(_id, state_dir: nil) = nil
      def read_responses(_id, since_time: nil, state_dir: nil) = []
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end

  def loader
    Class.new do
      define_singleton_method(:load) do |_id, state_dir: nil|
        Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: "/work")
      end
      define_singleton_method(:session_dir) { |id, state_dir: nil| File.join(state_dir.to_s, id) }
      define_singleton_method(:exist?) { |_id, state_dir: nil| true }
    end
  end

  # The app with a worker that is Live on +port+ (nil: no worker at all), whose
  # snapshot GET answers [status, body] (status nil: no reply came).
  def app(status: 200, body: nil, port: 4321)
    Samagotchi::Log.configure(path: log_path, level: :debug)
    app = Samagotchi::Web::App.new(manager: manager, state_dir: state_dir, session_class: loader,
                                   bridge_wait_timeout: 0, markdown: false)
    link = if port
             live_link({ port: port, version: Samagotchi::VERSION, protocol: Samagotchi::WorkerLink::PROTOCOL })
           else
             Samagotchi::WorkerLink::None.new
           end
    allow(app).to receive(:worker_link).and_return(link)
    allow(app).to receive(:bridge_get).and_call_original
    allow(app).to receive(:bridge_get).with("s1", "snapshot").and_return([status, body])
    app
  end

  def show(app)
    status, _headers, body = app.call(Rack::MockRequest.env_for("/api/sessions/s1", "HTTP_HOST" => "127.0.0.1"))
    expect(status).to eq(200)
    JSON.parse(body.first)
  end

  def web_records(event)
    return [] unless File.exist?(log_path)

    File.open(log_path) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.tag == "web" && r.event == event } }
  end

  it "says ok when the live worker's snapshot came, in one GET, and logs nothing" do
    snapshot = { "current_turn" => { "turn_id" => "t1", "prompt" => "go" } }
    app = app(status: 200, body: { "snapshot" => snapshot, "session_state_snapshot" => { "event_seq" => 7 } })
    data = show(app)

    expect(data["live_read"]).to eq("ok")
    expect(data["current_turn"]).to eq(snapshot["current_turn"])
    expect(data["last_event_seq"]).to eq(7)
    expect(app).to have_received(:bridge_get).with("s1", "snapshot").once
    expect(web_records("live_snapshot_failed")).to be_empty
  end

  it "says none when no worker owns the session, without asking the Bridge, and logs nothing" do
    app = app(port: nil)
    data = show(app)

    expect(data["live_read"]).to eq("none")
    expect(data["current_turn"]).to be_nil
    expect(app).not_to have_received(:bridge_get)
    expect(web_records("live_snapshot_failed")).to be_empty
  end

  it "says failed and logs the status, in one GET, when a live worker answers a non-200" do
    app = app(status: 500)
    data = show(app)

    expect(data["live_read"]).to eq("failed")
    expect(data["current_turn"]).to be_nil
    record = web_records("live_snapshot_failed").first
    expect(record.fields["why"]).to eq("status 500")
    expect(record.sid).to eq("s1")
    expect(record.fields["ms"].to_i).to be >= 0
    expect(app).to have_received(:bridge_get).with("s1", "snapshot").once
  end

  it "says failed and logs no reply when the Bridge never answered" do
    app = app(status: nil)
    data = show(app)

    expect(data["live_read"]).to eq("failed")
    record = web_records("live_snapshot_failed").first
    expect(record.fields["why"]).to eq("no reply")
    expect(app).to have_received(:bridge_get).with("s1", "snapshot").once
  end

  it "says failed when the Bridge answers 200 with no JSON body" do
    app = app(status: 200, body: nil)
    data = show(app)

    expect(data["live_read"]).to eq("failed")
    expect(web_records("live_snapshot_failed").first.fields["why"]).to eq("no snapshot in the answer")
    expect(app).to have_received(:bridge_get).with("s1", "snapshot").once
  end

  it "keeps a failed read's session as the file has it, without a stream cursor" do
    data = show(app(status: 503))

    expect(data["current_turn"]).to be_nil
    expect(data["replay"]).to eq([])
    expect(data["last_event_seq"]).to be_nil
    expect(data["last_event_id"]).to be_nil
    expect(data["session"]["status"]).to eq("idle")
  end

  # The app whose snapshot GET fails after +seconds+ on the show's own clock.
  def app_failing_after(seconds, status: nil)
    app = app(status: status)
    now = 100.0
    allow(app).to receive(:snapshot_clock) { now }
    allow(app).to receive(:bridge_get).with("s1", "snapshot") do
      now += seconds
      [status, nil]
    end
    allow(app).to receive(:bridge_event_seq).and_return(9)
    app
  end

  # The app whose snapshot read takes +snapshot+ seconds and whose payload +rest+.
  def app_taking(snapshot:, rest:, body:)
    app = app(body: body)
    now = 100.0
    allow(app).to receive(:snapshot_clock) { now }
    allow(app).to receive(:bridge_get).with("s1", "snapshot") do
      now += snapshot
      [200, body]
    end
    allow(app).to receive(:owner_show).and_wrap_original do |original, *args|
      now += rest
      original.call(*args)
    end
    app
  end

  it "logs a read of 500 ms or more at info, in its parts, and nothing of what the session says" do
    turn = { "turn_id" => "t1", "prompt" => "a secret prompt" }
    app = app_taking(snapshot: 0.45, rest: 0.05, body: { "snapshot" => { "current_turn" => turn } })
    _status, headers, = app.call(Rack::MockRequest.env_for("/api/sessions/s1", "HTTP_HOST" => "127.0.0.1"))

    records = web_records("show_slow")
    expect(records.map(&:level)).to eq(["INFO"])
    expect(records.first.sid).to eq("s1")
    expect(records.first.fields).to eq("ms" => "500", "snapshot_ms" => "450", "rest_ms" => "50",
                                       "bytes" => headers["Content-Length"], "running" => "true")
  end

  it "logs no read below 500 ms, and says when no turn runs" do
    show(app_taking(snapshot: 0.4, rest: 0.099, body: { "snapshot" => {} }))
    expect(web_records("show_slow")).to be_empty

    show(app_taking(snapshot: 0, rest: 2, body: { "snapshot" => {} }))
    expect(web_records("show_slow").first.fields).to include("rest_ms" => "2000", "running" => "false")
  end

  it "asks a worker that failed slowly nothing more: no event_seq, a frozen worker is waited for once" do
    [5, 30].each do |seconds|
      app = app_failing_after(seconds)

      expect(show(app).values_at("live_read", "last_event_seq")).to eq(["failed", nil])
      expect(app).to have_received(:bridge_get).with("s1", "snapshot").once
      expect(app).not_to have_received(:bridge_event_seq)
    end
  end

  it "still asks for the event_seq after a quick failure, and streams on from it" do
    [nil, 500, 200].each do |status|
      app = app_failing_after(4.9, status: status)

      expect(show(app).values_at("live_read", "last_event_seq")).to eq(["failed", 9])
      expect(app).to have_received(:bridge_event_seq).once
    end
  end

  it "still asks for the event_seq when the snapshot came without the state" do
    app = app(body: { "snapshot" => { "current_turn" => nil } })
    allow(app).to receive(:bridge_event_seq).and_return(9)

    expect(show(app).values_at("live_read", "last_event_seq")).to eq(["ok", 9])
    expect(app).to have_received(:bridge_event_seq).once
  end

  # The messages that wait in the session's input/ (SessionInbox.waiting_inputs).
  describe "the messages that wait on disk" do
    let(:session_dir) { File.join(state_dir, "s1") }

    def wait_on_disk(prompt, id, **) = Samagotchi::SessionInbox.write_input(session_dir, prompt: prompt, enqueued_id: id, client_id: "web:1", **)

    def live(queued: [])
      { "snapshot" => { "current_turn" => nil, "queued" => queued, "messages" => [] }, "session_state_snapshot" => { "event_seq" => 7 } }
    end

    def enqueued(data) = data["replay"].select { |event| event["type"] == "turn_enqueued" }.map { |event| event.slice("enqueued_id", "prompt", "delivery") }

    it "shows them with no worker, oldest first, as run at the next start" do
      wait_on_disk("run the tests", "q1")
      wait_on_disk("and lint", "q2", delivery: "queue")
      data = show(app(port: nil))

      expect(data["queued"]).to eq([
        { "enqueued_id" => "q1", "client_id" => "web:1", "prompt" => "run the tests", "delivery" => "next_start" },
        { "enqueued_id" => "q2", "client_id" => "web:1", "prompt" => "and lint", "delivery" => "next_start" }
      ])
      expect(enqueued(data)).to eq(data["queued"].map { |entry| entry.except("client_id") })
      expect(Dir.children(File.join(session_dir, "input")).length).to eq(2)
    end

    it "adds the ones a live worker doesn't name, with their own delivery, and names one in both once" do
      wait_on_disk("old", "q1")
      wait_on_disk("later", "q2", delivery: "queue")
      wait_on_disk("both", "q3")
      snapshot = live(queued: [{ "enqueued_id" => "taken", "prompt" => "its file is gone", "client_id" => "tui" },
                               { "enqueued_id" => "q3", "prompt" => "both", "client_id" => "web:1", "delivery" => "queue" }])
      data = show(app(body: snapshot))

      expect(data["queued"].map { |entry| [entry["enqueued_id"], entry["delivery"]] })
        .to eq([["taken", nil], ["q1", nil], %w[q2 queue], %w[q3 queue]])
      expect(enqueued(data).map { |event| event["enqueued_id"] }).to eq(%w[taken q1 q2 q3])
    end

    it "reads them after the snapshot, so one its turn took meanwhile isn't drawn as waiting too" do
      file = wait_on_disk("taken", "q1")
      app = app(body: live)
      allow(app).to receive(:bridge_get).with("s1", "snapshot") do
        Samagotchi::SessionInbox.claim_input_file(file)
        [200, { "snapshot" => { "current_turn" => { "turn_id" => "t1", "prompt" => "taken" }, "queued" => [] } }]
      end
      data = show(app)

      expect(data["queued"]).to eq([])
      expect(data["replay"].map { |event| event["type"] }).to eq(["turn_started"])
    end

    it "leaves out a session command's line and a message an earlier worker took" do
      wait_on_disk("/model fake", "q1")
      wait_on_disk("! ls", "q2")
      wait_on_disk("answered", "q3")
      Samagotchi::SessionInbox.write_output(session_dir, "done", enqueued_id: "q3")
      data = show(app(port: nil))

      expect(data["queued"]).to eq([])
      expect(data["replay"]).to eq([])
    end
  end
end
