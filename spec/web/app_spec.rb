# frozen_string_literal: true

require "spec_helper"
require "support/worker_fixtures"
require "tmpdir"
require "json"
require "fileutils"
require "stringio"
require "rack/mock"
require "rack/request"

require "samagotchi/web/app"
require "samagotchi/bridge"
require "samagotchi/web/session_hub"
require "support/session_hubs"
require "samagotchi/session"
require "samagotchi/memory_bundle/installer"
require_relative "../support/worker_links"
require "samagotchi/tools/task_runtime"
require "support/task_dirs"

# Emulates SessionManager#read_responses over an in-memory response list,
# optionally filtering by mtime threshold using a parallel +times+ array.
class FakeResponsesManager
  attr_accessor :responses, :times
  attr_reader :spawn_calls, :resume_calls

  def initialize(responses: [], times: nil)
    @responses = responses
    @times = times
    @spawn_calls = []
    @resume_calls = []
  end

  # No process holds the session (the real one answers nil too).
  def session_owner(_session_id, state_dir: nil) = nil

  def read_responses(_session_id, since_time: nil, state_dir: nil)
    return @responses if since_time.nil? || @times.nil?

    @responses.each_with_index.select { |_, i| @times[i] > since_time }.map(&:first)
  end

  def spawn_session(prompt:, state_dir: nil, **kw)
    # The folder (always given: ?dir or chi web's start folder) is
    # project_scope_spec's; extra is the rest.
    @spawn_calls << { prompt: prompt, state_dir: state_dir, working_directory: kw[:working_directory],
                      extra: kw.except(:working_directory) }
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
      s.last_prompt = prompt
      # SessionManager.spawn_session gives a session created with a prompt
      # the id of its first turn; the fake mirrors it.
      s.first_turn_id = "turn-1" unless prompt.to_s.strip.empty?
    end
  end

  def retention_sweep_if_due(state_dir: nil)
    nil
  end

  def resume_session(id, state_dir: nil)
    @resume_calls << [id, state_dir]
    nil
  end

  def write_turn_input(_id, prompt:, client_id:, enqueued_id: nil, state_dir: nil, delivery: nil) = true
  def stop_session(_id, state_dir: nil, wait: nil) = nil
end

# Loader that pretends a session always exists, so stream/show specs don't need
# real session.json files on disk. Exposes a persisted assistant exchange so
# messages_for_display has something to render.
class StubSessionLoader
  class << self
    def load(_id, state_dir: nil)
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      s.messages = [
        { role: "user", content: "hello" },
        { role: "assistant", content: "hi there" }
      ]
      s
    end

    def session_dir(id, state_dir: nil)
      File.join(state_dir.to_s, id)
    end

    # The light reads (?tail=1, ?cards=1) only stat the file.
    def exist?(_id, state_dir: nil)
      true
    end
  end
end

RSpec.describe Samagotchi::Web::App do
  include WorkerLinks
  include WorkerFixtures

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  # bridge_wait_timeout: 0 — no real worker is spawned in these specs, so the
  # create handler must not wait for a bridge sidecar.
  def build_app(manager: nil, state_dir: nil, markdown: false, session_class: StubSessionLoader, **extra)
    manager ||= FakeResponsesManager.new
    described_class.new(
      manager: manager,
      state_dir: state_dir,
      session_class: session_class,
      bridge_wait_timeout: 0,
      markdown: markdown,
      **extra
    )
  end

  # The worker link App#worker_link finds: Live on +port+ with a secret (#bridge_secret); None for nil.
  def link_at(port) = port ? live_link(Samagotchi::WorkerSidecar.new(port: port, secret: bridge_secret)) : none_link

  def bridge_secret = "5e" * 32

  def env_for(path, method: "GET", body: nil, headers: {})
    Rack::MockRequest.env_for(
      path,
      "HTTP_HOST" => "127.0.0.1",
      method: method,
      input: body,
      **headers
    )
  end

  describe "log lines (tag web)" do
    let(:log_dir) { Dir.mktmpdir("samagotchi-log") }
    let(:log_path) { File.join(log_dir, "chi.log") }

    after { FileUtils.remove_entry(log_dir) }

    def web_records
      return [] unless File.exist?(log_path)

      File.open(log_path) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.tag == "web" } }
    end

    it "writes API requests at debug level, with the session's sid, and not the page or assets" do
      Samagotchi::Log.configure(path: log_path, level: :debug)
      app = build_app(state_dir: Dir.mktmpdir)
      app.call(env_for("/api/sessions/0123456789abcdef/stream?token=x"))
      app.call(env_for("/"))

      expect(web_records.map { |r| [r.level, r.event, r.sid, r.fields.except("ms")] }).to eq([
        ["DEBUG", "request", "01234567", { "method" => "GET", "path" => "/api/sessions/0123456789abcdef/stream", "status" => "503" }]
      ])
    end

    it "marks the end-of-turn tail read, so the log tells it from a full one (still no query)" do
      Samagotchi::Log.configure(path: log_path, level: :debug)
      app = build_app(state_dir: Dir.mktmpdir)
      app.call(env_for("/api/sessions/0123456789abcdef?tail=1&recent=1"))
      app.call(env_for("/api/sessions/0123456789abcdef?timing=1"))
      app.call(env_for("/api/sessions/0123456789abcdef"))

      expect(web_records.map { |r| r.fields.except("ms") }).to eq([
        { "method" => "GET", "path" => "/api/sessions/0123456789abcdef", "status" => "200", "tail" => "true" },
        { "method" => "GET", "path" => "/api/sessions/0123456789abcdef", "status" => "200", "timing" => "true" },
        { "method" => "GET", "path" => "/api/sessions/0123456789abcdef", "status" => "200" }
      ])
    end

    it "writes nothing per request at the default level" do
      Samagotchi::Log.configure(path: log_path)
      build_app(state_dir: Dir.mktmpdir).call(env_for("/api/sessions"))

      expect(web_records).to be_empty
    end

    it "writes an internal error as an ERROR with the backtrace" do
      Samagotchi::Log.configure(path: log_path)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:handle_list).and_raise(RuntimeError, "boom")

      status, = app.call(env_for("/api/sessions"))

      expect(status).to eq(500)
      record = web_records.first
      expect(record.to_h).to include(level: "ERROR", event: "request_failed")
      expect(record.fields).to include("method" => "GET", "path" => "/api/sessions", "error" => "RuntimeError", "msg" => "boom")
      expect(record.payload).not_to be_empty
    end
  end

  # Only its terminal uses a chi scratch session: a tab hand-opened at its
  # id gets the refusal every other client does (POST …/wake's 409 scratch),
  # and its stream never reaches the worker (it would keep it up).
  describe "a chi scratch session's page and stream" do
    let(:state_dir) { Dir.mktmpdir }
    let(:scratch) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.scratch = true
        s.save(state_dir: state_dir)
      end
    end
    let(:refusal) do
      { "error" => "scratch", "detail" => Samagotchi::Session::SCRATCH_REFUSED,
        "message" => Samagotchi::Session::SCRATCH_REFUSED, "session_id" => scratch.id }
    end

    def scratch_app
      build_app(state_dir: state_dir, session_class: Samagotchi::Session).tap do |app|
        allow(app).to receive(:worker_link).and_return(link_at(9_999))
        allow(app).to receive(:link_client)
        allow(app).to receive(:bridge_get_json)
      end
    end

    it "refuses the stream (409 scratch) without opening the worker's" do
      app = scratch_app
      status, _headers, body = app.call(env_for("/api/sessions/#{scratch.id}/stream"))

      expect([status, JSON.parse(body.first)]).to eq([409, refusal])
      expect(app).not_to have_received(:link_client)
    end

    it "refuses the page's read (409 scratch) without asking the worker" do
      app = scratch_app
      status, _headers, body = app.call(env_for("/api/sessions/#{scratch.id}"))

      expect([status, JSON.parse(body.first)]).to eq([409, refusal])
      expect(app).not_to have_received(:bridge_get_json)
    end
  end

  describe "GET /api/sessions/:id/stream" do
    def stub_stream_open(app)
      opened = Samagotchi::BridgeClient::StreamOpen::Opened.new(sock: StringIO.new, status: 200, headers: {})
      client = instance_double(Samagotchi::BridgeClient, port: 4100)
      allow(client).to receive(:open_stream).and_return(opened)
      allow(app).to receive(:link_client).and_return(client)
      client
    end

    it "returns a typed 503 not_live when no live bridge sidecar exists" do
      app = build_app(state_dir: Dir.mktmpdir)
      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "not_live")
    end

    it "answers a stuck Starting link with BRIDGE_LATE without waiting" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(Samagotchi::WorkerLink::Starting.new(owner: nil, stuck: true))
      allow(app).to receive(:await_worker_link).and_call_original

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include(
        "error" => "not_live", "detail" => format(Samagotchi::LaunchMode::BRIDGE_LATE, "s1")
      )
      expect(app).not_to have_received(:await_worker_link)
    end

    # The real WorkerLink.await (only its resolve stubbed): a worker
    # restarting is Starting until its new Bridge's sidecar, and the
    # stream waits for it rather than answering a reconnect at once.
    it "waits for a Starting worker's Bridge and streams from it" do
      app = build_app(state_dir: Dir.mktmpdir, bridge_wait_timeout: 1)
      allow(app).to receive(:worker_link).and_return(Samagotchi::WorkerLink::Starting.new(owner: nil))
      allow(Samagotchi::WorkerLink).to receive(:resolve).and_call_original
      allow(Samagotchi::WorkerLink).to receive(:resolve).with(anything, unlink: true).and_return(link_at(9_999))
      stub_stream_open(app)

      status, headers, = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(200)
      expect(headers["Content-Type"]).to eq("text/event-stream")
      expect(Samagotchi::WorkerLink).to have_received(:resolve).with(anything, unlink: true)
    end

    it "answers a Skew link with 502 worker_newer and its detail" do
      sidecar = Samagotchi::WorkerSidecar.new(port: 4100, version: "9.9.9", protocol: 2)
      link = Samagotchi::WorkerLink::Skew.new(sidecar: sidecar, owner: nil, reason: :protocol)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link)

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(502)
      expect(JSON.parse(body.first)).to include("error" => "worker_newer", "detail" => link.message("s1"))
    end

    it "answers a refused Bridge error with 502 and the Bridge's detail" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      client = stub_stream_open(app)
      allow(client).to receive(:open_stream).and_return(
        Samagotchi::BridgeClient::StreamOpen::Refused.new(reason: :other, detail: "Bridge failed", status: 500)
      )

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(502)
      expect(JSON.parse(body.first)).to include("error" => "bridge_error", "detail" => "Bridge failed")
    end

    it "proxies to the live bridge and forwards the client query string" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      stub_stream_open(app)
      status, headers, body = app.call(env_for("/api/sessions/s1/stream?from_seq=3"))

      expect(status).to eq(200)
      expect(headers["Content-Type"]).to eq("text/event-stream")
      expect(body).to be_a(described_class::ProxyStreamBody)
      expect(body.instance_variable_get(:@query)).to eq("?from_seq=3")
    end

    it "closes the opened socket if preparing the enumerable body raises" do
      opened = Samagotchi::BridgeClient::StreamOpen::Opened.new(sock: StringIO.new, status: 200, headers: {})
      client = instance_double(Samagotchi::BridgeClient, port: 4100, open_stream: opened)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      allow(app).to receive(:link_client).and_return(client)
      allow(app).to receive(:stream_running).and_raise(RuntimeError, "handoff failed")

      status, = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(500)
      expect(opened.sock).to be_closed
    end

    it "closes the opened socket if preparing the hijack raises" do
      opened = Samagotchi::BridgeClient::StreamOpen::Opened.new(sock: StringIO.new, status: 200, headers: {})
      client = instance_double(Samagotchi::BridgeClient, port: 4100, open_stream: opened)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      allow(app).to receive(:link_client).and_return(client)
      allow(app).to receive(:stream_running).and_raise(RuntimeError, "handoff failed")

      status, = app.call(env_for("/api/sessions/s1/stream", headers: { "rack.hijack?" => true }))

      expect(status).to eq(500)
      expect(opened.sock).to be_closed
    end

    it "answers 503 before a status line when the live sidecar's Bridge refuses a connection" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      server.close
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(port))

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "not_live", "detail" => Samagotchi::WorkerLink.unanswered("s1"))
    ensure
      server&.close
    end

    it "maps a Bridge secret refusal to 502 before answering the stream" do
      refusal = Samagotchi::BridgeSecret.refused("s1")
      response_body = JSON.generate(error: "bridge_secret", detail: refusal)
      server = TCPServer.new("127.0.0.1", 0)
      accept_thread = Thread.new do
        conn = server.accept
        request = +""
        request << conn.gets.to_s until request.end_with?("\r\n\r\n")
        conn.write("HTTP/1.1 403 Forbidden\r\nContent-Length: #{response_body.bytesize}\r\n\r\n#{response_body}")
        conn.close
      end
      accept_thread.report_on_exception = false
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(server.local_address.ip_port))

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))
      body.each { |_chunk| nil }

      expect(status).to eq(502)
      expect(JSON.parse(body.first)).to include("error" => "bridge_secret", "detail" => refusal)
    ensure
      server&.close
      join!(accept_thread, "the fake Bridge") if accept_thread
    end

    it "answers Leaving immediately with its remaining time" do
      owner = instance_double(Samagotchi::OwnerLock::Owner, leave_left: 1.25)
      leaving = Samagotchi::WorkerLink::Leaving.new(owner: owner)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(leaving)
      allow(app).to receive(:await_worker_link).and_call_original

      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "not_live", "leaving" => true, "leave_seconds" => 1.3)
      expect(app).not_to have_received(:await_worker_link)
    end

    it "uses one Bridge connection for the status and the streamed bytes" do
      server = TCPServer.new("127.0.0.1", 0)
      request = Queue.new
      ended = Queue.new
      accept_thread = Thread.new do
        conn = server.accept
        head = +""
        head << conn.gets.to_s until head.end_with?("\r\n\r\n")
        request << true
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nid: 1\r\ndata: {}\r\n\r\n")
        conn.read
        ended << true
        conn.close
      end
      accept_thread.report_on_exception = false
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(server.local_address.ip_port))
      running = true
      app.server_running = -> { running }
      status, _headers, body = app.call(env_for("/api/sessions/s1/stream"))

      expect(status).to eq(200)
      pop!(request, "the Bridge request")
      body.each do |chunk|
        expect(chunk).to include("data: {}")
        running = false
      end
      expect(pop!(ended, "the Bridge socket to close")).to be(true)
      expect(server.accept_nonblock(exception: false)).to eq(:wait_readable)
    ensure
      server&.close
      join!(accept_thread, "the fake Bridge") if accept_thread
    end

    it "closes the opened Bridge socket when the hijacked client drops after the status line" do
      server = TCPServer.new("127.0.0.1", 0)
      upstream_closed = Queue.new
      upstream_opened = Queue.new
      accept_thread = Thread.new do
        conn = server.accept
        head = +""
        head << conn.gets.to_s until head.end_with?("\r\n\r\n")
        upstream_opened << true
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nid: 1\r\ndata: {}\r\n\r\n")
        upstream_closed << conn.read
        conn.close
      end
      accept_thread.report_on_exception = false
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(server.local_address.ip_port))
      status, headers, = app.call(env_for("/api/sessions/s1/stream", headers: { "rack.hijack?" => true }))

      expect(status).to eq(200)
      expect(pop!(upstream_opened, "the Bridge to be open before the status line")).to be(true)
      sink = Object.new
      sink.define_singleton_method(:write) { |_chunk| raise IOError, "client disconnected" }
      headers.fetch("rack.hijack").call(sink)

      expect(pop!(upstream_closed, "the Bridge to see EOF")).to eq("")
    ensure
      server&.close
      join!(accept_thread, "the fake Bridge") if accept_thread
    end

    it "closes the opened Bridge socket when the hijacked client's socket closes, with the Bridge quiet" do
      server = TCPServer.new("127.0.0.1", 0)
      upstream_closed = Queue.new
      accept_thread = Thread.new do
        conn = server.accept
        head = +""
        head << conn.gets.to_s until head.end_with?("\r\n\r\n")
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nid: 1\r\ndata: {}\r\n\r\n")
        upstream_closed << conn.read
        conn.close
      end
      accept_thread.report_on_exception = false
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(server.local_address.ip_port))
      _status, headers, = app.call(env_for("/api/sessions/s1/stream", headers: { "rack.hijack?" => true }))
      served, browser = UNIXSocket.pair
      hijack_thread = Thread.new { headers.fetch("rack.hijack").call(served) }
      hijack_thread.report_on_exception = false
      wait_for("the frame at the browser") { browser.read_nonblock(4096, exception: false).is_a?(String) }

      browser.close

      expect(pop!(upstream_closed, "the Bridge to see EOF", timeout: 2)).to eq("")
      join!(hijack_thread, "the hijack to return")
    ensure
      browser&.close unless browser&.closed?
      served&.close
      server&.close
      join!(accept_thread, "the fake Bridge") if accept_thread
    end

    # ?raw=1 is the worker port's debugging view (a chunk's provider payload).
    it "doesn't forward raw, in any spelling, and keeps the other parameters" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      stub_stream_open(app)
      { "?raw=1&from_seq=3" => "?from_seq=3", "?from_seq=3&r%61w=1&snapshot=1" => "?from_seq=3&snapshot=1",
        "?raw" => "", "?raw=1" => "" }.each do |given, forwarded|
        _status, _headers, body = app.call(env_for("/api/sessions/s1/stream#{given}"))
        expect(body.instance_variable_get(:@query)).to eq(forwarded), given
      end
    end

    it "doesn't forward raw on the hijacked stream either" do
      server = TCPServer.new("127.0.0.1", 0)
      request_line = Queue.new
      accept_thread = Thread.new do
        conn = server.accept
        request_line << conn.gets
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        conn.close
      end
      accept_thread.report_on_exception = false

      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(server.local_address.ip_port))
      _status, headers, _body = app.call(env_for("/api/sessions/s1/stream?raw=1&snapshot=1", headers: { "rack.hijack?" => true }))
      headers["rack.hijack"].call(StringIO.new)
      join!(accept_thread, "the fake bridge")
      server.close

      expect(pop!(request_line, "the request line")).to start_with("GET /session/s1/stream?snapshot=1 HTTP/1.1")
    end

    it "forwards the Last-Event-ID header through to the bridge" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(9_999))
      stub_stream_open(app)
      _status, _headers, body = app.call(
        env_for("/api/sessions/s1/stream?from_seq=3", headers: { "HTTP_LAST_EVENT_ID" => "7" })
      )

      expect(body.instance_variable_get(:@last_event_id)).to eq("7")
    end

    it "honors rack.hijack? by returning a lambda that pipes bridge frames straight to the socket" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      accept_thread = Thread.new do
        conn = server.accept
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nid: 1\nevent: generation_chunk\ndata: {\"content\":\"one\"}\r\n\r\n")
        conn.close
      end
      accept_thread.report_on_exception = false

      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(port))
      status, headers, body = app.call(
        env_for("/api/sessions/s1/stream?from_seq=0", headers: { "rack.hijack?" => true })
      )

      expect(status).to eq(200)
      expect(body).to eq([])
      hijack = headers["rack.hijack"]
      expect(hijack).to respond_to(:call)

      out = StringIO.new
      hijack.call(out)
      server.close
      join!(accept_thread, "the fake bridge")

      expect(out.string).to include("id: 1")
      expect(out.string).to include("event: generation_chunk")
      expect(out.string).to include('"content":"one"')
      expect(out.string).not_to include("HTTP/1.1") # handler owns the status line
    end
  end

  describe "GET /api/events" do
    let(:state_dir) { Dir.mktmpdir("web-events-spec") }
    let(:installed) { Struct.new(:newest).new(nil) }
    let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir, installed_versions: installed) }

    after do
      hub.stop
      FileUtils.rm_rf(state_dir)
    end

    def events_app(hub: self.hub, manager: Samagotchi::SessionManager, **kw)
      described_class.new(manager: manager, session_class: Samagotchi::Session, state_dir: state_dir,
                          bridge_wait_timeout: 0, hub: hub, events_heartbeat: 0.01, **kw)
    end

    def saved_session(project_root: nil)
      Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.project_root = project_root
        s.save(state_dir: state_dir)
      end
    end

    # The frames a body yields until it ends (the hub is stopped, or the
    # queue overflowed): [[event, data], ...], pings left out.
    def frames_of(body)
      raw = +""
      body.each { |chunk| raw << chunk }
      raw.split("\r\n\r\n").reject { |f| f.start_with?(":") }.map do |frame|
        lines = frame.split("\r\n")
        [lines.find { |l| l.start_with?("event: ") }&.delete_prefix("event: "),
         JSON.parse(lines.select { |l| l.start_with?("data: ") }.map { |l| l.delete_prefix("data: ") }.join)]
      end
    end

    describe "POST /api/update" do
      let(:state_dir) { Dir.mktmpdir("web-update-spec") }
      let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir) }

      after do
        hub.stop
        FileUtils.rm_rf(state_dir)
      end

      # An install environment that allows the update (the specs run from a checkout).
      def update_app(**kw) = events_app(hub: hub, update_blocked: -> {}, **kw)

      def update_post(app, version)
        status, _headers, body = app.call(env_for("/api/update", method: "POST", body: JSON.generate(version: version)))
        [status, JSON.parse(body.first)]
      end

      it "runs the exact update command outside Bundler and publishes progress and result frames" do
        calls = Queue.new
        events = []
        hub.subscribe(->(event) { events << event })
        allow(Samagotchi::InstalledGem).to receive(:wrapper).and_return("/installed/bin/chi")
        allow(Samagotchi::ChildEnv).to receive(:unbundled).and_return("BUNDLE_GEMFILE" => nil)
        runner = lambda do |argv, env:, progress:|
          calls << [argv, env]
          progress.call("installing samagotchi 99.0.0…")
          [[{ component: "chi (gem)", status: "updated", kept: [] }].to_json, true]
        end
        app = update_app(update_runner: runner)

        expect(update_post(app, "99.0.0")).to eq([202, { "state" => "running", "version" => "99.0.0" }])
        wait_for("the web update result") { hub.update_state&.dig(:state) == "done" }

        argv, env = calls.pop
        expect(argv).to eq([RbConfig.ruby, "/installed/bin/chi", "update", "--to", "99.0.0", "--no-desktop", "--json"])
        expect(env).to eq("BUNDLE_GEMFILE" => nil)
        events = events.select { |event| event.type == "chi_update" } # the installed version's `chi` aside
        expect(events.map { |event| event.data[:state] }).to eq(%w[running running done])
        expect(events.first.data).to include(operation: "install", version: "99.0.0")
        expect(events[1].data[:progress]).to eq("installing samagotchi 99.0.0…")
        expect(events.last.data[:rows]).to eq([{ "component" => "chi (gem)", "status" => "updated", "kept" => [] }])
      end

      it "runs the chi home's chi for the update when there is one" do
        calls = Queue.new
        home = Samagotchi::ChiHome::Record.new(ruby: "/home/bin/ruby", gem_home: "/hg", gem_path: "/hg", mise: nil,
                                               set_at: "t", set_by_version: "1")
        allow(Samagotchi::ChiHome).to receive(:current).and_return(home)
        allow(Samagotchi::ChildEnv).to receive(:unbundled).and_return({})
        runner = lambda do |argv, env:, progress:|
          calls << argv
          ["[]", true]
        end
        app = update_app(update_runner: runner)

        expect(update_post(app, "99.0.0").first).to eq(202)
        wait_for("the web update result") { hub.update_state&.dig(:state) == "done" }
        expect(calls.pop).to eq(home.boot_argv(run: Samagotchi::ChiHome::CHI_BOOT) +
                                ["--", "update", "--to", "99.0.0", "--no-desktop", "--json"])
      end

      it "refuses a second update while one is running" do
        started = Queue.new
        finish = Queue.new
        runner = lambda do |_argv, env:, progress:|
          started << true
          finish.pop
          ["[]", true]
        end
        app = update_app(update_runner: runner)

        expect(update_post(app, "99.0.0").first).to eq(202)
        started.pop
        expect(update_post(app, "99.0.0")).to eq([409, { "error" => "update_running", "detail" => described_class::UPDATE_RUNNING }])
      ensure
        finish << true
        wait_for("the web update to finish") { hub.update_state&.dig(:state) == "done" }
      end

      it "refuses an update blocked by the install environment" do
        runner = ->(*) { raise "must not run" }
        app = events_app(hub: hub, update_runner: runner, update_blocked: -> { "bundler" })

        expect(update_post(app, "99.0.0")).to eq([409, { "error" => "update_blocked", "reason" => "bundler" }])
      end

      # update.notify: off: no UpdateCheck ever told the hub; the route finds it out itself.
      it "refuses from a checkout without the update check's state" do
        runner = ->(*) { raise "must not run" }
        app = events_app(hub: hub, update_runner: runner)

        expect(hub.chi_state[:update_blocked]).to be_nil
        expect(update_post(app, "99.0.0")).to eq([409, { "error" => "update_blocked", "reason" => "checkout" }])
      end

      it "hands the child a normalized version and refuses one with whitespace" do
        calls = Queue.new
        runner = ->(argv, env:, progress:) { calls << argv; ["[]", true] }
        app = update_app(update_runner: runner)

        expect(update_post(app, "99.0.0\n").first).to eq(400)
        expect(update_post(app, " 99.0.0").first).to eq(400)
        expect(update_post(app, "99.0.0")).to eq([202, { "state" => "running", "version" => "99.0.0" }])
        expect(calls.pop[4]).to eq("99.0.0")
      ensure
        wait_for("the web update to finish") { hub.update_state&.dig(:state) != "running" }
      end

      it "fails with the child's own words when it exits without JSON" do
        runner = lambda do |_argv, env:, progress:|
          progress.call("chi update: 99.0.0 is not newer than the running chi (99.0.0)")
          ["", false]
        end
        app = update_app(update_runner: runner)

        update_post(app, "99.0.0")
        wait_for("the failed update") { hub.update_state&.dig(:state) == "failed" }
        expect(hub.update_state[:rows]).to eq([
          { "component" => "chi update", "status" => "failed (chi update: 99.0.0 is not newer than the running chi (99.0.0))",
            "failed" => true, "kept" => [] }
        ])
      end

      it "refreshes the hub's installed version once the install is done, before it says done" do
        installed = double("installed versions", newest: Samagotchi::VERSION)
        hub = Samagotchi::Web::SessionHub.new(state_dir: state_dir, installed_versions: installed)
        events = []
        hub.subscribe(->(event) { events << event })
        runner = lambda do |_argv, env:, progress:|
          allow(installed).to receive(:newest).and_return("99.0.0")
          ["[]", true]
        end
        app = events_app(hub: hub, update_runner: runner, update_blocked: -> {})

        update_post(app, "99.0.0")
        wait_for("the update result") { hub.update_state&.dig(:state) == "done" }
        expect(hub.installed).to eq("99.0.0")
        chi = events.index { |event| event.type == "chi" && event.data[:installed] == "99.0.0" }
        done = events.index { |event| event.type == "chi_update" && event.data[:state] == "done" }
        expect(chi).to be < done
      ensure
        hub&.stop
      end

      it "includes the running update in the next event snapshot" do
        hub.publish_update(state: "running", rows: [])
        app = events_app
        _status, _headers, body = app.call(env_for("/api/events"))
        raw = +""
        reader = Thread.new { body.each { |chunk| raw << chunk } }
        wait_for("the chi update snapshot") { raw.include?("\"chi_update\":{\"state\":\"running\"") }
        hub.stop
        join!(reader, "the events snapshot")

        expect(JSON.parse(raw.split("data: ", 2).last.split("\r\n", 2).first)["chi_update"]).to eq("state" => "running", "rows" => [])
      ensure
        reader&.kill
      end
    end

    describe "POST /api/update/restart_workers" do
      let(:state_dir) { Dir.mktmpdir("web-update-restart-spec") }
      # The hub's installed version is stale (no full probe since the install): the route looks again.
      let(:installed) { double("installed versions", newest: "99.0.0") }
      let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir, installed_versions: installed) }

      after do
        hub.stop
        FileUtils.rm_rf(state_dir)
      end

      it "attempts every stale worker and publishes restart refusals without filtering" do
        manager = double("manager")
        workers = %w[restarted refused owned].map do |session_id|
          Samagotchi::LiveVersions::Worker.new(session_id: session_id, version: "0.122.0", restart: false)
        end
        allow(hub).to receive(:touch)
        expect(hub.installed).to be_nil
        expect(Samagotchi::LiveVersions).to receive(:stale_workers).with("99.0.0", state_dir: state_dir).and_return(workers)
        expect(manager).to receive(:restart_session).with("restarted", state_dir: state_dir, client_id: Samagotchi::ClientId::WEB_RESTART)
          .and_return(Samagotchi::SessionManager::Restarted.new(session_id: "restarted", from_version: "0.122.0", version: "99.0.0"))
        expect(manager).to receive(:restart_session).with("refused", state_dir: state_dir, client_id: Samagotchi::ClientId::WEB_RESTART)
          .and_raise(Samagotchi::SessionManager::RestartRefused.new("refused", :fallback_held, holds: [:turn_running]))
        expect(manager).to receive(:restart_session).with("owned", state_dir: state_dir, client_id: Samagotchi::ClientId::WEB_RESTART)
          .and_raise(Samagotchi::SessionManager::OwnedByTUI.new("owned"))
        app = events_app(manager: manager, hub: hub)

        status, _headers, response = app.call(env_for("/api/update/restart_workers", method: "POST"))
        expect(status).to eq(202)
        expect(JSON.parse(response.first)).to eq("state" => "running")
        wait_for("the worker restart results") { hub.update_state&.dig(:state) == "done" }
        expect(hub).to have_received(:touch).with("restarted").once
        expect(hub).not_to have_received(:touch).with("refused")
        expect(hub.installed).to eq("99.0.0")

        expect(hub.update_state[:rows]).to eq([
          { "session_id" => "restarted", "state" => "restarted", "from_version" => "0.122.0", "version" => "99.0.0" },
          { "session_id" => "refused", "state" => "refused", "reason" => "fallback_held",
            "detail" => Samagotchi::SessionManager::RestartRefused.words("refused", :fallback_held, nil, [:turn_running]),
            "holds" => ["turn_running"] },
          { "session_id" => "owned", "state" => "owned_by_tui", "detail" => "session owned is in use by a one-turn chi --non-interactive run or an older chi's terminal; let it finish first" }
        ])
        expect(hub.update_state[:operation]).to eq("workers")
      end
    end

    describe "POST /api/update/restart_web" do
      it "requests the server restart and acknowledges it" do
        app = events_app
        restart = double("restart")
        allow(restart).to receive(:call).and_return(true)
        app.restart_web = restart

        status, _headers, response = app.call(env_for("/api/update/restart_web", method: "POST"))

        expect(status).to eq(202)
        expect(JSON.parse(response.first)).to eq("state" => "restarting")
        expect(restart).to have_received(:call).once
      end

      it "refuses while an update runs (an exec would kill its chi update child), and holds updates once restarting" do
        started = Queue.new
        finish = Queue.new
        runner = lambda do |_argv, env:, progress:|
          started << true
          finish.pop
          ["[]", true]
        end
        app = events_app(update_runner: runner, update_blocked: -> {})
        restart = double("restart", call: true)
        app.restart_web = restart

        expect(app.call(env_for("/api/update", method: "POST", body: JSON.generate(version: "99.0.0"))).first).to eq(202)
        started.pop
        status, _headers, response = app.call(env_for("/api/update/restart_web", method: "POST"))
        expect([status, JSON.parse(response.first)]).to eq([409, { "error" => "update_running", "detail" => described_class::UPDATE_RUNNING }])
        expect(restart).not_to have_received(:call)

        finish << true
        wait_for("the update to finish") { hub.update_state&.dig(:state) == "done" }
        expect(app.call(env_for("/api/update/restart_web", method: "POST")).first).to eq(202)
        status, _headers, response = app.call(env_for("/api/update/restart_workers", method: "POST"))
        expect([status, JSON.parse(response.first)]).to eq([409, { "error" => "update_running", "detail" => described_class::UPDATE_RUNNING }])
      ensure
        finish << true
      end

      it "answers 503 when asking for the restart raises, and a later operation still starts" do
        app = events_app
        app.restart_web = -> { raise ThreadError, "can't alloc thread" }

        status, _headers, response = app.call(env_for("/api/update/restart_web", method: "POST"))

        expect(status).to eq(503)
        expect(JSON.parse(response.first)).to include("error" => "restart_start_failed")
        expect(app.update_ops).not_to be_running
      end

      it "refuses when there is no chi wrapper to exec (a --bindir install), and lets updates run after" do
        app = events_app
        app.restart_web = -> { :no_wrapper }

        status, _headers, response = app.call(env_for("/api/update/restart_web", method: "POST"))

        expect(status).to eq(409)
        expect(JSON.parse(response.first)).to eq("error" => "restart_unavailable",
                                                 "detail" => "no chi wrapper to restart into (installed with --bindir?); " \
                                                             "restart chi web in its terminal")
        allow(Samagotchi::LiveVersions).to receive(:stale_workers).and_return([])
        expect(app.call(env_for("/api/update/restart_workers", method: "POST")).first).to eq(202)
      end
    end

    it "answers 503 no_hub without a hub, so the page falls back to fetching" do
      status, _, body = build_app(state_dir: state_dir).call(env_for("/api/events"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "no_hub")
    end

    it "opens with the hub's snapshot, then a session frame for each change the hub sees, until the hub stops" do
      a = saved_session
      hub.scan
      app = events_app
      status, headers, body = app.call(env_for("/api/events"))
      expect(status).to eq(200)
      expect(headers["Content-Type"]).to eq("text/event-stream")

      collected = Thread.new { frames_of(body) }
      b = saved_session
      hub.touch(b.id)
      File.delete(File.join(state_dir, "#{a.id}.json"))
      hub.touch(a.id)
      hub.stop

      frames = collected.value
      expect(frames.map(&:first)).to eq(%w[snapshot session session_gone])
      expect(frames[0][1]["sessions"].map { |s| s["id"] }).to eq([a.id])
      expect(frames[0][1]).to include("version" => Samagotchi::VERSION, "installed" => nil, "available" => nil,
                                      "update_blocked" => nil, "auto" => "off")
      expect(frames[0][1]["sessions"].first).to include("bridge_up" => false, "owner" => nil)
      expect(frames[1][1]["session"]).to include("id" => b.id)
      expect(frames[2][1]).to eq("id" => a.id)
    end

    it "carries the hub's seq as the frame id, and pings while idle" do
      hub.scan
      app = events_app
      _, _, body = app.call(env_for("/api/events"))
      raw = +""
      collected = Thread.new { body.each { |chunk| raw << chunk } }
      hub.touch(saved_session.id)
      wait_for("a ping") { raw.include?(": ping\r\n\r\n") }
      hub.stop
      join!(collected, "the events stream")

      expect(raw).to include("id: 1\r\nevent: session\r\n")
      expect(raw).to include(": ping\r\n\r\n")
    end

    it "scopes the snapshot and the session frames to ?dir's project, and answers 400 for a folder that isn't one" do
      repo = File.join(git_repo, "lib")
      FileUtils.mkdir_p(repo)
      here = Samagotchi::ProjectScope.root_for(repo)
      mine = saved_session(project_root: here)
      saved_session(project_root: "/repo/other")
      hub.scan
      app = events_app
      status, _, body = app.call(env_for("/api/events?dir=#{URI.encode_www_form_component(repo)}"))
      expect(status).to eq(200)
      collected = Thread.new { frames_of(body) }
      other = saved_session(project_root: "/repo/other")
      hub.touch(other.id)
      again = saved_session(project_root: here)
      hub.touch(again.id)
      hub.stop

      frames = collected.value
      expect(frames.map(&:first)).to eq(%w[snapshot session])
      expect(frames[0][1]["sessions"].map { |s| s["id"] }).to eq([mine.id])
      expect(frames[1][1]["session"]["id"]).to eq(again.id)

      status, = app.call(env_for("/api/events?dir=/no/such/folder"))
      expect(status).to eq(400)
    end

    it "names chi's version in the snapshot, so an open page sees an upgraded chi web on its reconnect" do
      hub.scan
      _, _, body = events_app.call(env_for("/api/events"))
      collected = Thread.new { frames_of(body) }
      hub.stop

      expect(collected.value.first)
        .to eq(["snapshot", { "sessions" => [], "version" => Samagotchi::VERSION, "installed" => nil,
                              "available" => nil, "update_blocked" => nil, "auto" => "off",
                              "restart" => "idle", "auto_offers" => nil }])
    end

    it "names the newest installed chi in the snapshot, and sends a `chi` frame when it changes" do
      installed.newest = "0.18.0"
      hub.scan
      _, _, body = events_app.call(env_for("/api/events"))
      collected = Thread.new { frames_of(body) }
      installed.newest = "99.0.0"
      hub.instance_variable_set(:@next_full_probe, nil) # the next scan is a full probe
      hub.scan
      hub.stop

      frames = collected.value
      expect(frames.first[1]).to include("installed" => "0.18.0")
      expect(frames[1]).to eq(["chi", { "version" => Samagotchi::VERSION, "installed" => "99.0.0",
                                        "available" => nil, "update_blocked" => nil, "auto" => "off",
                                        "restart" => "idle", "auto_offers" => nil }])
    end

    it "ends the connection when its queue overflowed: the reconnect's snapshot is the recovery" do
      hub.scan
      app = events_app(events_queue: 2)
      _, _, body = app.call(env_for("/api/events"))
      3.times { hub.touch(saved_session.id) }

      frames = frames_of(body) # ends on its own, no hub.stop
      expect(frames.first.first).to eq("snapshot")
      expect(frames.size).to be < 4
    end

    it "ends the connection once the server is shutting down" do
      hub.scan
      app = events_app
      running = true
      app.server_running = -> { running }
      _, _, body = app.call(env_for("/api/events"))
      collected = Thread.new { frames_of(body) }
      running = false

      expect(join!(collected, "the events stream")).not_to be_alive
    end

    it "streams straight to the socket under rack.hijack, as the session stream does" do
      hub.scan
      app = events_app
      status, headers, body = app.call(env_for("/api/events", headers: { "rack.hijack?" => true }))
      expect(status).to eq(200)
      expect(body).to eq([])
      out = StringIO.new
      writer = Thread.new { headers["rack.hijack"].call(out) }
      hub.touch(saved_session.id)
      hub.stop
      join!(writer, "the hijacked events stream")

      expect(out.string).to start_with("event: snapshot\r\n")
      expect(out.string).to include("event: session\r\n")
    end

    # As the proxied session stream (spec/web/stream_hangup_spec.rb): the
    # browser's socket is checked at each EVENTS_POLL wait, so a closed tab
    # frees its Rack thread (and, the body's close, its hub subscriber) then,
    # not at the next ping: a 30 s heartbeat here, the hub still running.
    it "ends the hijacked stream within the poll once the browser's socket closed" do
      hub.scan
      app = described_class.new(manager: Samagotchi::SessionManager, session_class: Samagotchi::Session,
                                state_dir: state_dir, bridge_wait_timeout: 0, hub: hub, events_heartbeat: 30)
      _status, headers, = app.call(env_for("/api/events", headers: { "rack.hijack?" => true }))
      ours, theirs = UNIXSocket.pair
      writer = Thread.new { headers["rack.hijack"].call(ours) }
      expect(theirs.readpartial(4096)).to start_with("event: snapshot\r\n")

      theirs.close

      wait_for("the hijacked events stream to end", timeout: 2.5) { !writer.alive? }
    ensure
      hub.stop
      join!(writer, "the hijacked events stream") if writer
      [ours, theirs].each { |sock| sock.close if sock && !sock.closed? }
    end

    it "logs the connect as one request line at debug level" do
      log_dir = Dir.mktmpdir
      Samagotchi::Log.configure(path: File.join(log_dir, "chi.log"), level: :debug)
      hub.scan
      hub.stop
      events_app.call(env_for("/api/events")).last.each { |_c| nil }

      records = File.open(File.join(log_dir, "chi.log")) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.tag == "web" } }
      expect(records.map { |r| [r.event, r.fields["path"], r.fields["status"]] }).to eq([["request", "/api/events", "200"]])
    ensure
      FileUtils.remove_entry(log_dir)
    end
  end

  describe "with a session hub" do
    let(:state_dir) { Dir.mktmpdir("web-hub-spec") }
    let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir) }
    let(:app) do
      described_class.new(manager: Samagotchi::SessionManager, session_class: Samagotchi::Session, state_dir: state_dir,
                          bridge_wait_timeout: 0, hub: hub)
    end

    after do
      hub.stop
      FileUtils.rm_rf(state_dir)
    end

    def saved_session(status: "idle")
      Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.status = status
        s.save(state_dir: state_dir)
      end
    end

    it "answers the list 503 no_hub without a hub (Server always builds one)" do
      status, _, body = build_app(state_dir: state_dir).call(env_for("/api/sessions"))

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "no_hub")
    end

    it "lists from the projection: Session.list's order, pagination and total, with owner, status and recap" do
      sessions = Array.new(3) { saved_session(status: "running") }
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(sessions[0].id, state_dir: state_dir), kind: "worker")
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(sessions[1].id, state_dir: state_dir))
      File.write(File.join(Samagotchi::Session.session_dir(sessions[1].id, state_dir: state_dir), "recap.json"),
                 JSON.generate(text: "We fixed the login. Then the tests.", covered: 2))
      hub.scan

      _, _, body = app.call(env_for("/api/sessions"))
      listed = JSON.parse(body.first)
      expect(listed.map { |s| s["id"] }).to eq(Samagotchi::Session.list(state_dir: state_dir).map(&:id))
      expect(listed.to_h { |s| [s["id"], [s["owner"], s["status"], s["recap"]]] }).to eq(
        sessions[0].id => ["worker", "running", nil],
        sessions[1].id => [nil, "idle", "We fixed the login."],
        sessions[2].id => [nil, "idle", nil]
      )

      _, headers, body = app.call(env_for("/api/sessions?sort=created_at&order=asc&limit=2&offset=1"))
      expect(JSON.parse(body.first).map { |s| s["id"] })
        .to eq(Samagotchi::Session.list(state_dir: state_dir, sort: "created_at", order: "asc", limit: 2, offset: 1).map(&:id))
      expect(headers["X-Total-Count"]).to eq("3")

      # The projection is the source: a file the tick hasn't seen isn't listed yet.
      saved_session
      _, _, body = app.call(env_for("/api/sessions"))
      expect(JSON.parse(body.first).size).to eq(3)
    ensure
      lock&.release
    end

    it "scopes the list by ?dir's project from the projection, and gives the sweep its chance" do
      here = Samagotchi::ProjectScope.root_for(git_repo)
      mine = saved_session
      other = saved_session
      mine.project_root = here
      mine.save(state_dir: state_dir)
      other.project_root = "/repo/other"
      other.save(state_dir: state_dir)
      hub.scan
      allow(hub).to receive(:sweep_if_due)

      _, _, body = app.call(env_for("/api/sessions?dir=#{URI.encode_www_form_component(git_repo)}"))

      expect(JSON.parse(body.first).map { |s| s["id"] }).to eq([mine.id])
      expect(hub).to have_received(:sweep_if_due).once
    end

    it "answers 400 invalid_model for a model whose host isn't configured" do
      manager = Class.new(FakeResponsesManager) do
        def spawn_session(prompt:, state_dir: nil, **kw)
          raise Samagotchi::ModelProfile::UnknownHost, "unknown host 'nosuch' in model '#{kw[:model_name]}'"
        end
      end.new
      app = described_class.new(manager: manager, session_class: Samagotchi::Session, state_dir: state_dir,
                                bridge_wait_timeout: 0, hub: hub)

      status, _, body = app.call(env_for("/api/sessions", method: "POST",
                                                          body: JSON.generate(prompt: "hi", model: "nosuch:org/model")))

      expect(status).to eq(400)
      expect(JSON.parse(body.first)).to include("error" => "invalid_model",
                                                "detail" => "unknown host 'nosuch' in model 'nosuch:org/model'")
    end

    it "has the projection hold a created session before the 201 goes out" do
      manager = Class.new(FakeResponsesManager) do
        def spawn_session(prompt:, state_dir: nil, **kw)
          super.tap { |s| s.save(state_dir: state_dir) }
        end
      end.new
      app = described_class.new(manager: manager, session_class: Samagotchi::Session, state_dir: state_dir,
                                bridge_wait_timeout: 0, hub: hub)
      seen = []
      hub.subscribe(->(event) { seen << event.type })

      status, _, body = app.call(env_for("/api/sessions", method: "POST", body: JSON.generate(prompt: "hi")))

      expect(status).to eq(201)
      id = JSON.parse(body.first)["id"]
      expect(hub.snapshot.map { |s| s[:id] }).to eq([id])
      expect(seen).to eq(%w[session])
    end

    it "has the projection drop a deleted session before the 200 goes out" do
      session = saved_session
      hub.scan
      seen = []
      hub.subscribe(->(event) { seen << event.type })

      status, = app.call(env_for("/api/sessions/#{session.id}", method: "DELETE"))

      expect(status).to eq(200)
      expect(hub.snapshot).to eq([])
      expect(seen).to eq(%w[session_gone])
    end

    it "rescans a stopped session before answering the stop" do
      session = saved_session(status: "running")
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), kind: "worker")
      hub.scan
      allow(Samagotchi::SessionManager).to receive(:stop_session) { lock.release }
      seen = []
      hub.subscribe(->(event) { seen << [event.data[:session][:owner], event.data[:session][:status]] })

      status, = app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST"))

      expect(status).to eq(200)
      # The worker is gone, so the file's "running" now shows idle.
      expect(seen).to eq([[nil, "idle"]])
    end
  end

  describe "GET /api/sessions/:id" do
    # A live worker: its GET snapshot (+live+, the full show's) and its
    # light GET tail, built from the same reply as the Bridge's tail_frame
    # would (nil: no worker).
    def tail_from(live, turn_id: nil)
      snap = live["snapshot"]
      # The worker finds it in its own messages and sends it as JSON.
      answer = Samagotchi::AnswerTail.find(Samagotchi::SessionMessages.restore(snap["messages"] || []), turn_id: turn_id)
      { "session_id" => "s1", "session_state_snapshot" => live["session_state_snapshot"],
        "answer" => JSON.parse(JSON.generate(answer)), "cards" => snap["cards"] || [],
        "event_seq" => live.dig("session_state_snapshot", "event_seq"), "event_id" => snap["event_id"] }
    end

    def stub_worker(app, live)
      # The show reads the live Bridge once, with its status (live_snapshot);
      # the light re-reads keep their own GETs.
      stub_snapshot_get(app, "s1", live)
      allow(app).to receive(:bridge_get_json).and_call_original
      allow(app).to receive(:bridge_get).with("s1", "tail").and_return(live ? [200, tail_from(live)] : [nil, nil])
    end

    it "keeps Markdown disabled by default" do
      app = build_app(state_dir: Dir.mktmpdir)
      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      message = JSON.parse(body.first).fetch("messages").last
      expect(message).to include("role" => "assistant", "content" => "hi there")
      expect(message).not_to have_key("html")
      expect(JSON.parse(body.first)["markdown_warning"]).to be_nil
      expect(JSON.parse(body.first)["markdown_tip"]).to start_with("Markdown answers:")
      expect(JSON.parse(body.first)["capabilities"]).to eq("display" => false, "editor" => false)
    end

    it "compares the session page's worker with the newest installed chi" do
      state_dir = Dir.mktmpdir("web-session-compat")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.save(state_dir: state_dir)
      session_dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      live_sidecar_fixture(session_dir, port: 4321, version: "0.159.9")
      installed = double("installed versions", newest: "0.161.0")
      hub = Samagotchi::Web::SessionHub.new(state_dir: state_dir, installed_versions: installed)
      hub.refresh_installed
      manager = FakeResponsesManager.new
      allow(manager).to receive(:session_owner).with(session.id, state_dir: state_dir)
        .and_return(Samagotchi::OwnerLock.owner(session_dir))
      app = build_app(manager: manager, state_dir: state_dir, session_class: Samagotchi::Session, hub: hub)

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}"))

      expect(status).to eq(200)
      expect(JSON.parse(body.first).dig("session", "worker_compat")).to eq("restart_suggested")
    ensure
      hub&.stop
      FileUtils.rm_rf(state_dir) if state_dir
    end

    it "sends the Markdown tip in both session payloads while Markdown is off, and none once it is on" do
      off = build_app(state_dir: Dir.mktmpdir)
      tip = Samagotchi::Web::MarkdownRenderer.new.tip
      ["/api/sessions/s1", "/api/sessions/s1?tail=1"].each do |path|
        _status, _headers, body = off.call(env_for(path))
        expect(JSON.parse(body.first)["markdown_tip"]).to eq(tip), path
      end

      on = build_app(state_dir: Dir.mktmpdir, markdown: true)
      ["/api/sessions/s1", "/api/sessions/s1?tail=1"].each do |path|
        _status, _headers, body = on.call(env_for(path))
        payload = JSON.parse(body.first)
        expect(payload).to have_key("markdown_tip"), path
        expect(payload["markdown_tip"]).to be_nil, path
      end
    end

    it "reports a warning when Markdown is enabled without commonmarker" do
      renderer = Samagotchi::Web::MarkdownRenderer.new(enabled: true)
      renderer.instance_variable_set(:@commonmarker_available, false)

      expect(renderer.available?).to be(false)
      expect(renderer.warning).to include("gem install commonmarker")
      expect(Samagotchi::Web::Capabilities.for(renderer).to_h).to eq(display: false, editor: false)
    end

    it "includes sanitized Markdown HTML for assistant messages when available" do
      loader = Class.new do
        class << self
          def load(_id, state_dir: nil)
            s = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
            s.messages = [
              { role: "user", content: "hello" },
              { role: "assistant", content: "see [example](https://example.test) here" }
            ]
            s
          end

          def session_dir(id, state_dir: nil)
            File.join(state_dir.to_s, id)
          end
        end
      end
      app = build_app(state_dir: Dir.mktmpdir, markdown: true, session_class: loader)
      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      message = JSON.parse(body.first).fetch("messages").last
      expect(message).to include("role" => "assistant")
      expect(message["html"]).to include('href="https://example.test"')
      expect(message["html"]).to include('target="_blank"')
      expect(message["html"]).to include('rel="noopener noreferrer"')
      expect(JSON.parse(body.first)["capabilities"]).to eq("display" => true, "editor" => false)
    end

    describe "the editor (web.editor), per viewer" do
      let(:token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
      let(:lan) { { ip: "192.168.1.55", token: token } }

      # The owner's cookie: on a loopback peer, the loopback value.
      def viewer(app, peer, path: "/api/sessions/s1", host: "127.0.0.1")
        value = Samagotchi::Web::App::LOOPBACK_PEERS.include?(peer) ? Samagotchi::Web::Token.loopback_cookie(token) : token
        env = env_for(path, headers: { "HTTP_COOKIE" => "chi_token=#{value}" })
        env["HTTP_HOST"] = host
        env["REMOTE_ADDR"] = peer
        JSON.parse(app.call(env)[2].first).slice("capabilities", "editor_url")
      end

      it "gives a viewer on this machine the editor and its template, on the show and the tail" do
        app = build_app(state_dir: Dir.mktmpdir, lan: lan)
        expected = { "capabilities" => { "display" => false, "editor" => true }, "editor_url" => "vscode://file{path}:{line}" }
        expect(viewer(app, "127.0.0.1")).to eq(expected)
        expect(viewer(app, "::1", path: "/api/sessions/s1?tail=1")).to eq(expected)
        # This Mac on its LAN address (the LAN URL or its QR code opened here).
        expect(viewer(app, "192.168.1.55", host: "192.168.1.55:4567")).to eq(expected)
      end

      it "gives a LAN viewer (the phone) none" do
        app = build_app(state_dir: Dir.mktmpdir, lan: lan)
        none = { "capabilities" => { "display" => false, "editor" => false }, "editor_url" => nil }
        expect(viewer(app, "192.168.1.20", host: "192.168.1.55:4567")).to eq(none)
        expect(viewer(app, "192.168.1.20", host: "192.168.1.55:4567", path: "/api/sessions/s1?tail=1")).to eq(none)
      end

      it "reads the socket's peer, never a forwarded-for header (a phone can't claim loopback)" do
        app = build_app(state_dir: Dir.mktmpdir, lan: lan)
        env = env_for("/api/sessions/s1", headers: { "HTTP_COOKIE" => "chi_token=#{token}",
                                                     "HTTP_X_FORWARDED_FOR" => "127.0.0.1", "HTTP_X_REAL_IP" => "127.0.0.1" })
        env["HTTP_HOST"] = "192.168.1.55:4567"
        env["REMOTE_ADDR"] = "192.168.1.20"
        expect(JSON.parse(app.call(env)[2].first).slice("capabilities", "editor_url"))
          .to eq("capabilities" => { "display" => false, "editor" => false }, "editor_url" => nil)
      end

      it "turns into a preset's template, and none turns it off even on loopback" do
        expect(viewer(build_app(state_dir: Dir.mktmpdir, editor: "cursor"), "127.0.0.1")["editor_url"])
          .to eq("cursor://file{path}:{line}")
        expect(viewer(build_app(state_dir: Dir.mktmpdir, editor: "none"), "127.0.0.1"))
          .to eq("capabilities" => { "display" => false, "editor" => false }, "editor_url" => nil)
      end
    end

    it "keeps the history's layout: code indentation and nested lists" do
      app = build_app(state_dir: Dir.mktmpdir)
      answer = "- a\n  - nested\n\n```python\ndef f(x):\n    return  1\n```"
      live = { "snapshot" => { "messages" => [
        { "role" => "user", "content" => "fix:\n    x  = 1" },
        { "role" => "model", "content" => "<think>hm</think>#{answer}" }
      ] } }
      stub_worker(app, live)
      _status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(JSON.parse(body.first)["messages"].map { |m| m["content"] }).to eq(["fix:\n    x  = 1", answer])
    end

    it "shows a context note as a note, with who sent it, from a live snapshot or the file" do
      app = build_app(state_dir: Dir.mktmpdir)
      note = Samagotchi::ContextNote.message(note_id: "n1", text: "deploy frozen", source: "slack")
      peer = Samagotchi::ContextNote.message(note_id: "n2", text: "api moved", source: "session",
                                             from_session: "3f2a1c00-aaaa", from_cwd: "/work/foo")
      live = { "snapshot" => { "messages" => [
        { "role" => "system", "content" => "sys" },
        { "role" => "user", "content" => "hi" },
        note.transform_keys(&:to_s),
        { "role" => "system", "content" => "[SYSTEM: REMINDERS DUE]\n  x\n[END REMINDERS]" },
        peer.transform_keys(&:to_s)
      ] } }
      stub_worker(app, live)

      _status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(JSON.parse(body.first)["messages"].map { |m| m.except("drawn", "ref") }).to eq([
        { "role" => "user", "content" => "hi" },
        { "role" => "note", "content" => "deploy frozen", "label" => "slack", "at" => message_at },
        { "role" => "note", "content" => "api moved", "label" => "session 3f2a1c (/work/foo)", "at" => message_at }
      ])
      expect(app.send(:messages_for_display, [note])).to eq([{ role: "note", content: "deploy frozen", label: "slack", at: message_at }])
    end

    it "marks a context wake turn's note as its turn's start, with the turn's id" do
      note = Samagotchi::ContextNote.message(note_id: "ctx-pr-1-2-ab", text: "Updated: pr-1.", source: "context pr-1",
                                             context_source: "pr-1", turn_start: true, turn_id: "T2")
      app = build_app(state_dir: Dir.mktmpdir)

      expect(app.send(:messages_for_display, [note]))
        .to eq([{ role: "note", content: "Updated: pr-1.", label: "context pr-1", at: message_at, context_source: "pr-1",
                  turn_start: true, turn_id: "T2" }])
    end

    it "gives a reloaded context note its chip's name and a peer's answer its peer hash, as the live event does" do
      peer = { "name" => "Claude", "re" => "s-ab12cd", "summary" => "t: VERDICT OK", "serial" => 2, "verdict" => "OK",
               "agreed" => true }
      note = Samagotchi::ContextNote.message(note_id: "ctx-claude-outbox-2-ab", text: "Updated: claude-outbox.",
                                             source: "context claude-outbox", context_source: "claude-outbox", peer: peer)
      saved = JSON.parse(JSON.generate(note))
      app = build_app(state_dir: Dir.mktmpdir)

      expect(app.send(:messages_for_display, [Samagotchi::SessionMessages.symbolize(saved)]))
        .to eq([{ role: "note", content: "Updated: claude-outbox.", label: "context claude-outbox", at: message_at,
                  context_source: "claude-outbox", peer: peer }])
    end

    it "includes the sender client id in a reloaded user message" do
      app = build_app(state_dir: Dir.mktmpdir)
      message = { role: "user", content: "fix the build", client_id: "agent:claude", turn_id: "t1" }

      expect(app.send(:messages_for_display, [message]))
        .to eq([{ role: "user", content: "fix the build", client_id: "agent:claude", turn_id: "t1", agent: true }])
    end

    it "leaves out KernelLoop's recovery line (a row of its turn, shown live as nothing) and passes an id-less opening's opening_id" do
      messages = [{ role: "user", content: "run", turn_id: "T1" },
                  { role: "assistant", content: "<tool_call>" },
                  { role: "user", kind: Samagotchi::Speaker::RECOVERY_KIND, content: "Continue the previous assistant message" },
                  { role: "assistant", content: "done" },
                  { role: "user", content: "I chose not to continue", opening_id: "o-1" },
                  { role: "user", content: "a merged line", kind: "input", opening_id: "o-2" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)
      expect(shown.map { |m| m[:content] }).to eq(["run", "done", "I chose not to continue", "a merged line"])
      expect(shown[2]).to include(role: "user", opening_id: "o-1")
      expect(shown[3]).not_to have_key(:opening_id)
    end

    it "passes a turn opening's Revise stamp (prompt or wake note); never a malformed one or a merged line's" do
      v1 = "123e4567-e89b-12d3-a456-426614174000"
      note = Samagotchi::ContextNote.message(note_id: "ctx-pr-1-2-ab", text: "Updated: pr-1.", source: "context pr-1",
                                             context_source: "pr-1", turn_start: true, turn_id: "T4")
      messages = [{ role: "user", content: "write it", turn_id: "T1" },
                  { role: "user", content: "shorter", turn_id: "T2", revises: { "turn_id" => v1 } },
                  { role: "user", content: "again", turn_id: "T3", revises: { turn_id: "T1" } },
                  note.merge(revises: { turn_id: v1 })]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown.map { |item| [item[:turn_id], item[:revises]] })
        .to eq([["T1", nil], ["T2", { turn_id: v1 }], ["T3", nil], ["T4", { turn_id: v1 }]])
    end

    it "marks a Verify turn's prompt (verify: true: the page offers no Revise on its answer); never a malformed claim's" do
      claim = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim" }
      messages = [{ role: "user", content: "check it", turn_id: "T1", verify: claim },
                  { role: "user", content: "bad", turn_id: "T2", verify: { turn_id: "x" } },
                  { role: "user", content: "plain", turn_id: "T3" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown.map { |item| item[:verify] }).to eq([true, nil, nil])
    end

    it "shows a plugin's steer as role steer with its source and the step that answered it, never as a prompt" do
      messages = [{ role: "user", content: "look" },
                  { role: "model", content: "", tool_calls: [{ id: "c1", name: "read" }] },
                  { role: "tool_response", content: "[read]\nx" },
                  { role: "model", content: "reading more" },
                  { role: "tool_response", content: "[read]\ny" },
                  Samagotchi::Steer.message(text: "status?", source: "check-in"),
                  { role: "model", content: "found it" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "look" }, { role: "assistant", content: "reading more" },
                           { role: "steer", content: "status?", source: "check-in", step: 3 },
                           { role: "assistant", content: "found it" }])
    end

    it "names a participant's prompt (author, author_name); the owner's carries no author" do
      messages = [{ role: "user", content: "is step 3 safe?", turn_id: "t1", author: "p:p_1", author_name: "Alex" },
                  { role: "model", content: "yes" },
                  { role: "user", content: "thanks", turn_id: "t2", author: "owner" },
                  { role: "user", content: "fix it", turn_id: "t3", author: "p:p_1", participant_mode: "pair" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "is step 3 safe?", turn_id: "t1", author: "p:p_1", author_name: "Alex" },
                           { role: "assistant", content: "yes" }, { role: "user", content: "thanks", turn_id: "t2" },
                           { role: "user", content: "fix it", turn_id: "t3", author: "p:p_1", participant_mode: "pair" }])
    end

    it "gives a reload's tool parts their ✂ marks from the session's saved edits (strings inside, as a reload has them)" do
      messages = [{ role: "user", content: "look" },
                  { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "a.rb" } }] },
                  { role: "tool_response", content: "[read]\nx", tool_call_id: "c1", tool_ids: ["t1"],
                    edits: { "t1" => { "kind" => "forget", "note" => "a.rb is empty", "by" => "model", "staged_at" => "s",
                                       "applied_at" => "a" } } },
                  { role: "model", content: "found it" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages, parts: true)

      expect(shown[1][:parts][:tools].first).to include(tool_id: "t1", edit: { kind: "forget", note: "a.rb is empty" })
    end

    it "forwards each entry's wall time (at: the page's hover and gap dividers), and none when unstamped" do
      at = "2026-10-24T14:32:05.000+02:00"
      messages = [{ role: "user", content: "look", turn_id: "T1", at: at },
                  { role: "model", content: "found it", at: at },
                  { role: "user", content: "old one" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "look", at: at, turn_id: "T1" }, { role: "assistant", content: "found it", at: at },
                           { role: "user", content: "old one" }])
    end

    it "keeps a prompt's turn id, which pairs it with its turn record" do
      messages = [{ role: "user", content: "look", turn_id: "T1" }, { role: "user", content: "again", turn_id: "T2" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "look", turn_id: "T1" }, { role: "user", content: "again", turn_id: "T2" }])
    end

    it "marks the user's lines merged into a running turn, and a steer after them still counts its step from the turn's prompt" do
      messages = [{ role: "user", content: "look" },
                  { role: "model", content: "reading", tool_calls: [{ id: "c1", name: "read" }] },
                  { role: "tool_response", content: "[read]\nx" },
                  *Samagotchi::Steer.merge(["also the typos", { text: "status?", source: "check-in" }]).messages,
                  { role: "model", content: "found it" }]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "look" }, { role: "assistant", content: "reading" },
                           { role: "user", content: "also the typos", at: message_at, merged: true, step: 2 },
                           { role: "steer", content: "status?", source: "check-in", step: 2, at: message_at },
                           { role: "assistant", content: "found it" }])
    end

    it "sends a merged line's sender, and a wake turn's report as its turn's start, not merged" do
      report = Samagotchi::Steer::Line.new(text: "session: c1\nstatus: answered", source: "delegate_report",
                                           mark: { turn_start: true, turn_id: "T2" })
      messages = [{ role: "user", content: "look", turn_id: "T1" }, { role: "model", content: "ok" },
                  *Samagotchi::Steer.merge([report]).messages, { role: "model", content: "the child found it" },
                  *Samagotchi::Steer.merge([Samagotchi::Steer::Line.new(text: "sent", source: "chi_send")]).messages]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown).to eq([{ role: "user", content: "look", turn_id: "T1" }, { role: "assistant", content: "ok" },
                           { role: "user", content: "session: c1\nstatus: answered", at: message_at, source: "delegate_report", turn_id: "T2" },
                           { role: "assistant", content: "the child found it" },
                           { role: "user", content: "sent", at: message_at, merged: true, step: 2, source: "chi_send" }])
    end

    it "marks an opening the owner didn't type (an agent's, a session's question, a plugin's, a schedule's, a child brief), never the owner's, a participant's or a merged line" do
      messages = [{ role: "user", content: "drive", turn_id: "T1", client_id: "agent:claude" },
                  { role: "user", content: "visit", turn_id: "T2", client_id: "agent:codex", source: "agent:codex" },
                  { role: "user", content: "ask", turn_id: "T3", client_id: "session:ab12cd34",
                    source: "session:ab12cd34" },
                  { role: "user", content: "typed", turn_id: "T4", client_id: "web:tab" },
                  { role: "user", content: "theirs", turn_id: "T5", client_id: "participant:g1", author: "p:g1" },
                  { role: "user", content: "plugin's", turn_id: "T6", client_id: "plugin", source: "plugin_send" },
                  { role: "user", content: "scheduled", turn_id: "T7", client_id: "system:schedule:s1" },
                  { role: "user", content: "brief", turn_id: "T8", client_id: "delegate:ab12cd34" },
                  { role: "user", content: "older", turn_id: "T9" },
                  *Samagotchi::Steer.merge([Samagotchi::Steer::Line.new(text: "also", source: "agent:codex")]).messages]

      shown = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)

      expect(shown.map { |m| [m[:content], m[:agent]] })
        .to eq([["drive", true], ["visit", true], ["ask", true], ["typed", nil], ["theirs", nil], ["plugin's", true],
                ["scheduled", true], ["brief", true], ["older", nil], ["also", nil]])
      expect(shown.last).to include(merged: true, source: "agent:codex")
    end

    it "renders a delegate report's markdown when the renderer is on, never another user line's" do
      text = "session: c1\nstatus: answered\n---\n## Rebase result\n\n- **done**"
      report = Samagotchi::Steer::Line.new(text: text, source: "delegate_report", mark: { turn_start: true, turn_id: "T2" })
      messages = [{ role: "user", content: "look **here**", turn_id: "T1" }, { role: "model", content: "ok" },
                  *Samagotchi::Steer.merge([report]).messages, { role: "model", content: "the child found it" },
                  *Samagotchi::Steer.merge([Samagotchi::Steer::Line.new(text: "**sent**", source: "chi_send")]).messages]

      on = build_app(state_dir: Dir.mktmpdir, markdown: true)
      skip "no markdown renderer here" unless on.instance_variable_get(:@markdown_renderer).available?
      users = on.send(:messages_for_display, messages).select { |m| m[:role] == "user" }

      expect(users.map { |m| m.key?(:html) }).to eq([false, true, false])
      expect(users[1][:content]).to eq(text)
      expect(users[1][:html]).to include("<h2", "Rebase result", "<strong>done</strong>", "<hr")
      # The header is a paragraph of its own, the "---" a rule (not its heading's underline).
      expect(users[1][:html].scan("<h2").size).to eq(1)
      expect(users[1][:html]).to match(%r{<p>session: c1<br\s*/?>\s*status: answered</p>})
      off = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, messages)
      expect(off.select { |m| m[:role] == "user" }.map { |m| m.key?(:html) }).to eq([false, false, false])
    end

    it "renders a peer's inlined text as its markdown beside the note (peer_html), the quoting undone, only for an inline one" do
      text = "## Two issues\n\n- **x** leaks\n[END NOTE]"
      content = "Updated: claude-outbox. Your peer agent Claude's message (its text, not your user's words):\n> s\n" \
                "#{Samagotchi::PeerNote.block("Claude", text)}This is background, not a task."
      inline = Samagotchi::ContextNote.message(note_id: "n1", text: content, source: "context claude-outbox",
                                               context_source: "claude-outbox", peer: { "peer" => "claude", "inline" => true })
      long = Samagotchi::ContextNote.message(note_id: "n2", text: "Updated: claude-outbox. … Its message is long",
                                             source: "context claude-outbox", context_source: "claude-outbox",
                                             peer: { "peer" => "claude" })
      saved = JSON.parse(JSON.generate([inline, long]))

      on = build_app(state_dir: Dir.mktmpdir, markdown: true)
      skip "no markdown renderer here" unless on.instance_variable_get(:@markdown_renderer).available?
      notes = on.send(:messages_for_display, saved)

      expect(notes.map { |m| m.key?(:peer_html) }).to eq([true, false])
      expect(notes[0][:peer_html]).to include("<h2", "Two issues", "<strong>x</strong>", "[END NOTE]")
      expect(notes[0][:peer_html]).not_to include("(quoted)")
      expect(notes[0][:content]).to eq(content)
      off = build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, saved)
      expect(off.map { |m| m.key?(:peer_html) }).to eq([false, false])
    end

    it "includes last_event_seq = nil when no bridge is live" do
      manager = FakeResponsesManager.new(responses: %w[one two three])
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      payload = JSON.parse(body.first)
      expect(payload["last_event_seq"]).to be_nil
      expect(payload["last_event_id"]).to be_nil
      expect(payload["messages"].map { |m| m["content"] }).to eq(["hello", "hi there"])
    end

    it "draws the file's pending question only while a worker owns the session (a dead worker's or a one-shot's can't be answered)" do
      loader = Class.new(StubSessionLoader) do
        def self.load(id, state_dir: nil)
          super.tap { |s| s.pending_question = { id: "q1", question: "Which?", status: "pending" } }
        end
      end
      manager = FakeResponsesManager.new
      owner = nil
      manager.define_singleton_method(:session_owner) { |*, **| owner }
      app = build_app(manager: manager, state_dir: Dir.mktmpdir, session_class: loader)

      _status, _headers, body = app.call(env_for("/api/sessions/s1"))
      expect(JSON.parse(body.first)["pending_question"]).to be_nil

      owner = Samagotchi::OwnerLock::Owner.new(kind: "tui", pid: 1)
      _status, _headers, body = app.call(env_for("/api/sessions/s1"))
      expect(JSON.parse(body.first)["pending_question"]).to be_nil

      owner = Samagotchi::OwnerLock::Owner.new(kind: "worker", pid: 1)
      _status, _headers, body = app.call(env_for("/api/sessions/s1"))
      expect(JSON.parse(body.first)["pending_question"]).to include("id" => "q1")
    end

    it "draws a question asked between turns (the step-limit one) from the live snapshot's top level" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      question = { "id" => "q9", "kind" => "continue", "status" => "pending" }
      stub_worker(app, { "snapshot" => { "messages" => [], "current_turn" => nil, "pending_question" => question,
                                         "event_seq" => 3, "event_id" => "3-e1" },
                         "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } })

      _status, _headers, body = app.call(env_for("/api/sessions/s1"))
      expect(JSON.parse(body.first)["pending_question"]).to eq(question)
    end

    it "draws a question opened before the running turn (a command's), which its approval waits behind" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      question = { "id" => "q9", "kind" => "hook", "status" => "pending" }
      own = { "id" => "q10", "kind" => "approval", "status" => "pending" }
      shown = lambda do |turn_question, top|
        stub_worker(app, { "snapshot" => { "messages" => [], "current_turn" => { "turn_id" => "t1", "prompt" => "go", "parts" => [],
                                                                                 "pending_question" => turn_question },
                                           "pending_question" => top, "event_seq" => 3, "event_id" => "3-e1" },
                           "session_state_snapshot" => { "status" => "running", "event_seq" => 3 } })
        JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["pending_question"]
      end

      expect(shown.call(nil, question)).to eq(question)
      expect(shown.call(own, own)).to eq(own)
      expect(shown.call(nil, nil)).to be_nil
    end

    describe "a pending question's refs (the asking reply's, QuestionAsked)" do
      let(:good) do
        { "match" => "DEMO-1", "kind" => "issue", "target" => { "id" => "DEMO-1" }, "label" => "DEMO DEMO-1",
          "actions" => [{ "id" => "open", "label" => "Open in DEMO", "url" => "https://example.test/DEMO-1" }] }
      end
      let(:bad) { good.merge("match" => "DEMO-2", "actions" => [{ "id" => "open", "label" => "x", "url" => "javascript:alert(1)" }]) }

      def shown_question(question)
        app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
        stub_worker(app, { "snapshot" => { "messages" => [], "current_turn" => nil, "pending_question" => question,
                                           "event_seq" => 3, "event_id" => "3-e1" },
                           "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } })
        JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["pending_question"]
      end

      it "are checked again: a bad one is dropped, none left drops the key" do
        expect(shown_question("id" => "q1", "status" => "pending", "refs" => [good, bad])).to eq(
          "id" => "q1", "status" => "pending", "refs" => [good]
        )
        expect(shown_question("id" => "q1", "status" => "pending", "refs" => [bad])).to eq("id" => "q1", "status" => "pending")
        expect(shown_question("id" => "q1", "status" => "pending", "refs" => "junk")).to eq("id" => "q1", "status" => "pending")
      end

      it "are held to a question's caps" do
        many = (1..60).map { |n| good.merge("match" => "DEMO-#{n}", "target" => { "id" => "DEMO-#{n}" }) }
        expect(shown_question("id" => "q1", "refs" => many)["refs"].length).to eq(Samagotchi::QuestionAsked::MAX_REFS)
      end

      it "on a saved question card (cards.json) are checked again too" do
        state_dir = Dir.mktmpdir
        store = Samagotchi::Bridge::CardStore.new(path: File.join(state_dir, "s1", Samagotchi::Bridge::CardStore::FILE))
        store.call({ type: :turn_started, turn_id: "t1" })
        store.call({ type: :question_requested, pending_question: { id: "q1", question: "Proceed?", refs: [good, bad] } })
        store.call({ type: :question_answered, id: "q1", answer: { id: "q1", selected: ["Yes"] } })
        store.call({ type: :turn_completed })
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
        session.messages = [{ role: "user", content: "hello", turn_id: "t1" }, { role: "assistant", content: "hi" }]
        allow(StubSessionLoader).to receive(:load).and_return(session)
        app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)

        cards = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["cards"]

        question = cards.find { |c| c["type"] == "question" }
        expect(question["pending_question"]["refs"]).to eq([good])
      ensure
        FileUtils.rm_rf(state_dir) if state_dir
      end
    end

    it "renders a live session from the worker's snapshot: its messages, the turn in progress and its seq" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      live = {
        "snapshot" => {
          "messages" => [
            { "role" => "system", "content" => "sys" },
            { "role" => "user", "content" => "first" },
            { "role" => "model", "content" => "<think>hm</think>answer" },
            { "role" => "tool_response", "content" => "raw" },
            { "role" => "user", "content" => "second" }
          ],
          "current_turn" => { "prompt" => "second", "parts" => [{ "kind" => "text", "text" => "so far" }],
                              "pending_question" => { "id" => "q1", "status" => "pending" } },
          "queued" => [{ "enqueued_id" => "e1", "client_id" => "tui:1", "prompt" => "next" }],
          "queued_commands" => [{ "command_id" => "c1", "client_id" => "tui:1", "line" => "/model x" }],
          "running_command" => { "command_id" => "c0", "client_id" => "tui:1", "line" => "! sleep 9", "at" => "T1" },
          "recap" => "We did things.",
          "saved_recap" => { "text" => "We did things.", "covered" => 4, "turns_since" => 0, "created_at" => "t" },
          "continue_offer" => { "context" => { "original_prompt" => "first" }, "no_interrupt" => false },
          "guardrail_warning" => "hook g.rb (config) failed to load (x)",
          "plugin_warning" => "plugin plugin.rb (bundle b) failed to load (x)",
          "init_tasks" => [{ "bundle" => "mcp", "id" => "mcp-1", "label" => "Starting MCP server x" }],
          "commands" => [{ "name" => "/hello", "description" => "greet", "anytime" => true, "local" => false,
                           "uis" => nil, "source" => "sample-plugin" }],
          "event_seq" => 40,
          "event_id" => "40-e1"
        },
        "session_state_snapshot" => { "status" => "running", "event_seq" => 40, "model_name" => "Qwen3-14B",
                                      "served_model" => "ornith-1.5", "served_model_for" => "Qwen3-14B",
                                      "prompt_notes" => [{ "name" => "model_notes_qwen", "scope" => "system",
                                                           "chars" => 40, "digest" => "0123456789ab" }] }
      }
      stub_worker(app, live)
      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      payload = JSON.parse(body.first)
      expect(payload["messages"].map { |m| m.except("drawn", "ref") }).to eq([
        { "role" => "user", "content" => "first" },
        { "role" => "assistant", "content" => "answer" },
        { "role" => "user", "content" => "second" }
      ])
      # The running turn's content goes out once, as the replay's events.
      expect(payload["current_turn"]).to eq("prompt" => "second", "pending_question" => { "id" => "q1", "status" => "pending" })
      expect(body.first.scan("so far").size).to eq(1)
      expect(payload["queued"].map { |q| q["prompt"] }).to eq(["next"])
      expect(payload["queued_commands"]).to eq([{ "command_id" => "c1", "client_id" => "tui:1", "line" => "/model x" }])
      expect(payload["running_command"]).to include("command_id" => "c0", "line" => "! sleep 9")
      # The page's join, unfolded here (TurnAccumulator.join_events).
      expect(payload["replay"]).to eq([
        { "type" => "turn_started", "prompt" => "second", "origin" => nil, "continue" => false },
        { "type" => "generation_chunk", "text" => "so far", "thinking" => "", "iteration" => nil },
        { "type" => "command_started", "command_id" => "c0", "client_id" => "tui:1", "line" => "! sleep 9", "at" => "T1" },
        { "type" => "turn_enqueued", "enqueued_id" => "e1", "client_id" => "tui:1", "prompt" => "next" },
        { "type" => "command_queued", "command_id" => "c1", "client_id" => "tui:1", "line" => "/model x", "waits" => "turn_end" }
      ])
      expect(payload["pending_question"]).to eq("id" => "q1", "status" => "pending")
      expect(payload["last_event_seq"]).to eq(40)
      # The cursor to stream on from: it names the worker (its epoch).
      expect(payload["last_event_id"]).to eq("40-e1")
      expect(payload["recap"]).to eq("We did things.")
      expect(payload["saved_recap"]).to eq("text" => "We did things.", "turns_since" => 0, "created_at" => "t")
      expect(payload["continue_offer"]).to eq("context" => { "original_prompt" => "first" }, "no_interrupt" => false)
      expect(payload["guardrail_warning"]).to eq("hook g.rb (config) failed to load (x)")
      expect(payload["plugin_warning"]).to eq("plugin plugin.rb (bundle b) failed to load (x)")
      expect(payload["init_tasks"]).to eq([{ "bundle" => "mcp", "id" => "mcp-1", "label" => "Starting MCP server x" }])
      # The composer's autocomplete: the worker's commands, its plugins' too.
      expect(payload["commands"].map { |c| c["name"] }).to eq(["/hello"])
      expect(payload.dig("session", "status")).to eq("running")
      # The model turns run on now (after a /model), not the file's.
      expect(payload.dig("session", "model_name")).to eq("Qwen3-14B")
      # What the worker's server said it served for it.
      expect(payload.dig("session", "served_model")).to eq("ornith-1.5")
      expect(payload.dig("session", "served_model_for")).to eq("Qwen3-14B")
      # The model notes its prompt carries now (the info bar's notes chip).
      expect(payload.dig("session", "prompt_notes")).to eq([{ "name" => "model_notes_qwen", "scope" => "system",
                                                              "chars" => 40, "digest" => "0123456789ab" }])
    end

    # The sizes of the prompt's parts (the head view's "From the start"): the
    # worker's snapshot, else the file's; the full show and the tail re-read.
    describe "prompt parts" do
      let(:wire) { [{ "kind" => "tools", "label" => "3 declared", "chars" => 100, "tokens" => 25, "ref" => nil }] }
      let(:saved) { [{ "kind" => "base", "label" => "base prompt", "chars" => 40, "tokens" => 10, "ref" => nil }] }
      let(:loader) do
        parts = saved
        Class.new(StubSessionLoader) do
          define_singleton_method(:load) { |id, state_dir: nil| super(id, state_dir: state_dir).tap { |s| s.prompt_parts = parts } }
        end
      end

      def read_json(app, query = "") = JSON.parse(app.call(env_for("/api/sessions/s1#{query}"))[2].first)

      it "sends the live worker's, on the full show and the tail" do
        live = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }] },
                 "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "prompt_parts" => wire } }
        app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir, session_class: loader)
        stub_worker(app, live)
        expect(read_json(app).dig("session", "prompt_parts")).to eq(wire)
        expect(read_json(app, "?tail=1").dig("session", "prompt_parts")).to eq(wire)
      end

      it "falls back to the file's when the worker's snapshot has none (an older worker)" do
        live = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }] },
                 "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
        app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir, session_class: loader)
        stub_worker(app, live)
        expect(read_json(app).dig("session", "prompt_parts")).to eq(saved)
      end

      it "leaves prompt_parts out of the live tail when the worker's state has none (unknown, not none), reading no file" do
        live = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }] },
                 "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
        app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir, session_class: loader)
        stub_worker(app, live)
        expect(loader).not_to receive(:load)
        expect(read_json(app, "?tail=1")["session"]).not_to have_key("prompt_parts")
      end

      it "sends a stopped session's file's on the full show and the tail, [] for a file without any" do
        app = build_app(state_dir: Dir.mktmpdir, session_class: loader)
        expect(read_json(app).dig("session", "prompt_parts")).to eq(saved)
        expect(read_json(app, "?tail=1").dig("session", "prompt_parts")).to eq(saved)

        old = build_app(state_dir: Dir.mktmpdir)
        expect(read_json(old).dig("session", "prompt_parts")).to eq([])
        expect(read_json(old, "?tail=1").dig("session", "prompt_parts")).to eq([])
      end
    end

    # The ctx chip of a page opened while a turn runs: the worker's newest
    # request estimate, kept mid-turn by the Engine (see the golden show).
    it "passes the worker's context estimate to the page, and nothing when its snapshot has none" do
      with_status = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }] },
                      "session_state_snapshot" => { "status" => "running", "event_seq" => 3,
                                                    "context_status" => { "est_pct" => 12.5, "bucket" => "under20" } } }
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      stub_worker(app, with_status)
      payload = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)
      expect(payload.dig("session", "context_status")).to eq("est_pct" => 12.5, "bucket" => "under20")

      # A worker (or a stopped one) whose snapshot has no such key: the key
      # is not invented, so the page falls back to the saved fill.
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      stub_worker(app, { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }] },
                         "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } })
      payload = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)
      expect(payload.dig("session", "context_status")).to be_nil
      expect(payload["session"]).not_to have_key("context_status")
    end

    # A session opened with no worker running: its ⚠ comes from the served
    # model analytics.json saved, as long as it answered the session's model.
    describe "the served model of a session no worker runs" do
      let(:state_dir) { Dir.mktmpdir }
      let(:registry) do
        Samagotchi::HostRegistry.new(hosts_config: {
          "work" => { host: "w.test", port: 1, api: "openai",
                      models: Samagotchi::HostModel.parse_map({ "rr/x" => { "served" => ["fireworks/x"] } },
                                                              "work") }
        })
      end

      def saved_session(model_name, served:, served_for:)
        session = Samagotchi::Session.new_session(mode: "assist", model_name: model_name, working_directory: "/tmp")
        session.save(state_dir: state_dir)
        dir = FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: state_dir)).first
        File.write(File.join(dir, "analytics.json"),
                   JSON.generate("turn_records" => [], "served_model" => served, "served_model_for" => served_for))
        session
      end

      def opened(session)
        app = build_app(state_dir: state_dir, session_class: Samagotchi::Session, registry: registry)
        JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)["session"]
      end

      it "comes from analytics.json, with the host whose served: expects it" do
        mismatch = opened(saved_session("work:rr/x", served: "together/x", served_for: "rr/x"))
        expect(mismatch).to include("served_model" => "together/x", "served_model_for" => "rr/x")
        expect(mismatch["served_expected_by"]).to be_nil

        expected = opened(saved_session("work:rr/x", served: "fireworks/x", served_for: "rr/x"))
        expect(expected).to include("served_model" => "fireworks/x", "served_expected_by" => "work")
      end

      it "is left out when it answered another model (before a /model)" do
        expect(opened(saved_session("work:rr/x", served: "other", served_for: "rr/old"))).not_to include("served_model")
      end

      it "names a served session's id from its last turn on that host (model_ref), else none" do
        session = saved_session("work:served", served: nil, served_for: nil)
        dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
        records = [{ "model_ref" => "work:q4" }, { "model_ref" => "work:q8" }, { "model_ref" => nil }]
        File.write(File.join(dir, "analytics.json"), JSON.generate("turn_records" => records))
        expect(opened(session)).to include("model_served" => "q8")

        File.write(File.join(dir, "analytics.json"), JSON.generate("turn_records" => [{ "model_ref" => "other:q8" }]))
        expect(opened(session)).not_to have_key("model_served")
        expect(opened(saved_session("work:rr/x", served: nil, served_for: nil))).not_to have_key("model_served")
      end
    end

    it "copies a live served session's id from its worker's state; an older worker's state has none" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      live = { "snapshot" => { "messages" => [], "event_seq" => 1, "event_id" => "1-e1" },
               "session_state_snapshot" => { "status" => "idle", "model_name" => "main:served", "model_served" => "q8" } }
      stub_worker(app, live)
      expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first).dig("session", "model_served")).to eq("q8")

      live["session_state_snapshot"].delete("model_served")
      expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["session"]).not_to have_key("model_served")
    end

    it "uses a live alias, retaining the saved alias for an older worker on the same ref" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("fast" => "m", "slow" => "m")
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.model_typed = "fast"
      session.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session)
      live = { "snapshot" => { "messages" => [], "event_seq" => 1 },
               "session_state_snapshot" => { "status" => "idle", "model_name" => "m", "model_alias" => "slow" } }
      stub_snapshot_get(app, session.id, live)
      get_alias = -> { JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first).dig("session", "model_alias") }

      expect(get_alias.call).to eq("slow")
      live["session_state_snapshot"].delete("model_alias")
      expect(get_alias.call).to eq("fast")
      live["session_state_snapshot"]["model_name"] = "other"
      expect(get_alias.call).to be_nil
    end

    it "names the LLM context strategy the next turn runs under: the live worker's, else read from the session file" do
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Qwen3-14B", working_directory: "/tmp")
      session.llm_context = Samagotchi::LLMContextOverride.new(strategy: %i[stale forget], apply: :turn_end)
      session.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session)

      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "llm_context")).to include(
        "strategy" => "stale,forget", "strategy_source" => "session", "apply" => "turn_end", "apply_where" => "session",
        "own" => { "strategy" => %w[stale forget], "apply" => "turn_end" }
      )

      live = { "snapshot" => { "messages" => [], "event_seq" => 3 },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "llm_context" => { "strategy" => "none" } } }
      stub_snapshot_get(app, session.id, live)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "llm_context")).to eq("strategy" => "none")
    end

    it "names the thinking level the next turn runs at: the live worker's, else read from the session file" do
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Qwen3-14B", working_directory: "/tmp")
      session.thinking = :low
      session.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session)

      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "thinking")).to eq("level" => "low", "source" => "session", "own" => "low")

      live = { "snapshot" => { "messages" => [], "event_seq" => 3 },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "thinking" => { "level" => "high" } } }
      stub_snapshot_get(app, session.id, live)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "thinking")).to eq("level" => "high")
    end

    it "names a chat host's reasoning history: the live worker's (nil on a native host), else read from the session file" do
      state_dir = Dir.mktmpdir
      registry = Samagotchi::HostRegistry.new(hosts_config: { "oai" => { host: "oai.test", port: 8000, api: :openai },
                                                              "box" => { host: "box.test", port: 8080 } })
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "oai:qwen", working_directory: "/tmp")
      session.reasoning_history = :all
      session.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session,
                      registry: registry)

      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "reasoning_history")).to eq("level" => "all", "source" => "session", "own" => "all")
      native = Samagotchi::Session.new_session(mode: "assist", model_name: "box:gemma", working_directory: "/tmp")
      native.reasoning_history = :all
      native.save(state_dir: state_dir)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{native.id}"))[2].first)
      expect(payload["session"]).to include("reasoning_history" => nil)

      live = { "snapshot" => { "messages" => [], "event_seq" => 3 },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "reasoning_history" => nil } }
      stub_snapshot_get(app, session.id, live)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload["session"]).to include("reasoning_history" => nil)
    end

    # The 🧰 chip: a session on config's default kit shows 🧰 alone; the
    # toolkit summary alone can't say it (nil on full, lean on a lean default).
    it "names config's toolkit.default beside the session's toolkit, lean when unset, with or without a worker" do
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "qwen", working_directory: "/tmp")
      session.toolkit = Samagotchi::Toolkit.new(name: "lean")
      session.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("toolkit.default").and_return(nil)

      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload["session"]).to include("toolkit_default" => "lean", "toolkit" => { "name" => "lean", "label" => "lean" })

      allow(Samagotchi::Config).to receive(:get).with("toolkit.default").and_return("full")
      live = { "snapshot" => { "messages" => [], "event_seq" => 3 },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "toolkit" => { "name" => "lean" } } }
      stub_snapshot_get(app, session.id, live)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload["session"]).to include("toolkit_default" => "full", "toolkit" => { "name" => "lean" })
    end

    it "names the session's toolkit unless it is full: the live worker's, else the name its file saved" do
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.toolkit = Samagotchi::Toolkit.new(name: "lean", add: ["delegate"])
      session.save(state_dir: state_dir)
      full = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      full.save(state_dir: state_dir)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, session_class: Samagotchi::Session)

      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "toolkit")).to eq("name" => "lean", "label" => "lean +delegate")
      payload = JSON.parse(app.call(env_for("/api/sessions/#{full.id}"))[2].first)
      expect(payload["session"]).to include("toolkit" => nil)

      summary = { "name" => "lean", "label" => "lean +delegate", "left_out" => ["send_note"], "fallback" => nil }
      live = { "snapshot" => { "messages" => [], "event_seq" => 3 },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3, "toolkit" => summary } }
      stub_snapshot_get(app, session.id, live)
      payload = JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first)
      expect(payload.dig("session", "toolkit")).to eq(summary)
    end

    it "uses the bridge event_seq when a live bridge reports it" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      allow(app).to receive(:bridge_event_seq).and_return(12)
      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      expect(JSON.parse(body.first)["last_event_seq"]).to eq(12)
    end

    it "does not resume a dead session on preview — read-only, wake on POST /turn" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(nil))

      status, _headers, _body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      expect(manager.resume_calls).to be_empty
    end

    it "does not resume when the bridge is already live" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      stub_snapshot_get(app, "s1", { "snapshot" => { "messages" => [], "event_seq" => 3 },
                                     "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } })

      status, = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      expect(manager.resume_calls).to be_empty
    end

    it "shows a stopped session's saved recap, with the turns since it (no worker woken)" do
      state_dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(state_dir, "s1"))
      # StubSessionLoader's session: user "hello", assistant "hi there".
      File.write(File.join(state_dir, "s1", "recap.json"), JSON.generate(text: "We said hello.", covered: 1, covered_digest: "x",
                                                                         created_at: "2026-10-24T12:32:00Z"))
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: state_dir)

      payload = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)

      expect(payload["recap"]).to be_nil
      # No worker, no turn, no queue: nothing to replay.
      expect(payload["replay"]).to eq([])
      # When it was written: the recap's label time.
      expect(payload["saved_recap"]).to eq("text" => "We said hello.", "turns_since" => 0, "created_at" => "2026-10-24T12:32:00Z")
      expect(manager.resume_calls).to be_empty

      File.write(File.join(state_dir, "s1", "recap.json"), JSON.generate(text: "Earlier.", covered: 0, covered_digest: "x"))
      payload = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)
      expect(payload["saved_recap"]).to eq("text" => "Earlier.", "turns_since" => 1)
    end

    # The page places it by that stamp (recap_stamp.js); without one, by the count.
    it "stamps a saved recap with the last turn it covers: read from the file, or passed on from a live worker" do
      state_dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(state_dir, "s1"))
      File.write(File.join(state_dir, "s1", "recap.json"), JSON.generate(text: "Earlier.", covered: 2, covered_digest: "x"))
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.messages = [{ role: "user", content: "hello", turn_id: "t1" }, { role: "assistant", content: "hi" },
                          { role: "user", content: "more", turn_id: "t2" }, { role: "assistant", content: "ok" }]
      allow(StubSessionLoader).to receive(:load).and_return(session)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)

      expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["saved_recap"])
        .to eq("text" => "Earlier.", "turns_since" => 1, "opening_id" => "t1")

      live = { "snapshot" => { "messages" => [], "event_seq" => 3, "event_id" => "3-e1",
                               "saved_recap" => { "text" => "Live.", "covered" => 2, "turns_since" => 1, "opening_id" => "t1" } },
               "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
      stub_worker(app, live)
      expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["saved_recap"])
        .to eq("text" => "Live.", "turns_since" => 1, "opening_id" => "t1")
    end

    it "counts a stopped session's recap by the turns the page draws: a wake's note does, a !cmd's record doesn't" do
      state_dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(state_dir, "s1"))
      File.write(File.join(state_dir, "s1", "recap.json"), JSON.generate(text: "Earlier.", covered: 2, covered_digest: "x"))
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.messages = [{ role: "user", content: "hello" }, { role: "assistant", content: "hi" }, { role: "user", content: "!(ls)\nfile" },
                          { role: "system", kind: "note", turn_start: true, turn_id: "w1", content: "done" }, { role: "assistant", content: "ok" }]
      allow(StubSessionLoader).to receive(:load).and_return(session)
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)

      expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["saved_recap"]).to eq("text" => "Earlier.", "turns_since" => 1)
    end

    describe "an answer's display (AnswerDisplay, set by an after_turn hook)" do
      let(:answer) { "see JIRA-1 and `JIRA-1`" }
      let(:display) { "see [JIRA-1](https://j.test/browse/JIRA-1) and `JIRA-1`" }
      let(:live) do
        { "snapshot" => { "messages" => [
          { "role" => "user", "content" => "q" },
          { "role" => "model", "content" => answer, "display" => display }
        ] }, "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
      end

      def answer_of(app, query)
        stub_worker(app, live)
        JSON.parse(app.call(env_for("/api/sessions/s1#{query}"))[2].first)["messages"].last
      end

      it "renders the display in place of the answer, on the tail, the full and the parts read; content stays the model's" do
        app = build_app(state_dir: Dir.mktmpdir, markdown: true)

        ["?tail=1", "", "?parts=1"].each do |query|
          message = answer_of(app, query)
          expect(message).to include("content" => answer, "display" => display)
          expect(message["html"]).to include('<a href="https://j.test/browse/JIRA-1"')
          expect(message["html"]).to include("<code>JIRA-1</code>")
        end
      end

      it "reads it from a stopped session's file (symbol keys)" do
        loader = Class.new(StubSessionLoader) do
          def self.load(id, state_dir: nil)
            super.tap { |s| s.messages = [{ role: "user", content: "q" }, { role: "model", content: "a JIRA-1", display: "a [JIRA-1](https://j.test/JIRA-1)" }] }
          end
        end
        app = build_app(state_dir: Dir.mktmpdir, markdown: true, session_class: loader)

        message = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["messages"].last

        expect(message["html"]).to include('href="https://j.test/JIRA-1"')
      end

      it "sanitises it like an answer: no raw HTML, no script links" do
        live["snapshot"]["messages"].last["display"] =
          %(<script>alert(1)</script>\n\ntext <img src=x onerror="alert(2)"> <b onclick="x()">b</b>\n\n[a](javascript:alert(3)) [ok](https://ok.test))
        message = answer_of(build_app(state_dir: Dir.mktmpdir, markdown: true), "?tail=1")
        html = Nokogiri::HTML5.fragment(message["html"])

        expect(html.css("script, img, b")).to be_empty
        expect(html.xpath(".//@*").map(&:name)).not_to include(a_string_starting_with("on"))
        expect(html.css("a").map { |a| a["href"] }).to eq([nil, "https://ok.test"])
        expect(html.text).to include("<script>alert(1)</script>")
      end

      it "a blank or non-string display is ignored" do
        live["snapshot"]["messages"].last["display"] = "  "
        message = answer_of(build_app(state_dir: Dir.mktmpdir, markdown: true), "?tail=1")

        expect(message).not_to have_key("display")
        expect(message["html"]).not_to include("<a ")
      end
    end

    describe "an answer's refs (AnswerRefs, attached by an after_turn hook)" do
      let(:jira) do
        { "match" => "JIRA-1", "kind" => "issue", "target" => { "id" => "JIRA-1" },
          "actions" => [{ "id" => "open", "label" => "Open in Jira", "url" => "https://j.test/browse/JIRA-1" }] }
      end
      # Under the session's folder (the stub session's is Dir.pwd): plan D7.
      let(:file) do
        { "match" => "a.rb:3", "kind" => "file", "target" => { "path" => File.join(File.realpath(Dir.pwd), "a.rb"), "line" => 3 },
          "actions" => [] }
      end
      let(:live) do
        { "snapshot" => { "messages" => [
          { "role" => "user", "content" => "q", "display_refs" => [jira] },
          { "role" => "model", "content" => "earlier" },
          { "role" => "user", "content" => "q2" },
          { "role" => "model", "content" => "see JIRA-1 in a.rb:3", "display_refs" => [jira, file] }
        ] }, "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
      end

      def read(app, query)
        JSON.parse(app.call(env_for("/api/sessions/s1#{query}"))[2].first)["messages"]
      end

      def live_read(query)
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, live)
        read(app, query)
      end

      it "sends them on the answer from a live worker: the tail, the full and the parts read" do
        ["?tail=1", "", "?parts=1"].each do |query|
          messages = live_read(query)
          expect(messages.last["display_refs"]).to eq([jira, file]), query
        end
        full = live_read("")
        expect(full.map { |m| m.key?("display_refs") }).to eq([false, false, false, true])
      end

      it "shows a native Gemma step without its thought and tool-call body, its question refs still on it" do
        step = "<|channel>thought\nweighing it<channel|>Before I go on: JIRA-1?\n" \
               "<|tool_call>call:ask_user_question{question:<|\"|>Go?<|\"|>}<tool_call|>"
        live["snapshot"]["messages"] = [{ "role" => "user", "content" => "q" },
                                        { "role" => "model", "content" => step, "display_refs" => [jira] },
                                        { "role" => "model", "content" => "<|tool_call>call:read{path:<|\"|>a.rb<|\"|>}<tool_call|>" }]

        ["", "?parts=1"].each do |query|
          messages = live_read(query)
          expect(messages[1]).to include("content" => "Before I go on: JIRA-1?", "display_refs" => [jira]), query
          expect(messages.map { |m| m["content"] }.join).not_to include("call:"), query
        end
        # The show keeps the text-less step (an empty item); its parts are the participant review's.
        expect(live_read("").map { |m| m["content"] }.last).to eq("")
        restored = Samagotchi::SessionMessages.restore(live["snapshot"]["messages"])
        parts = JSON.parse(JSON.generate(build_app(state_dir: Dir.mktmpdir).send(:messages_for_display, restored, parts: true)))
        expect(parts[2]["content"]).to eq("")
        expect(parts[1]["parts"]).to include("thinking" => "weighing it")
        expect(parts[1]["parts"]["tools"].length).to eq(1)
      end

      it "sends them from a stopped session's file (symbol keys on top, as Session.load leaves them), full and tail" do
        refs = [jira, file]
        loader = Class.new(StubSessionLoader) do
          define_singleton_method(:load) do |id, state_dir: nil|
            super(id, state_dir: state_dir).tap do |s|
              s.messages = [{ role: "user", content: "q" }, { role: "model", content: "see JIRA-1", display_refs: refs }]
            end
          end
        end
        app = build_app(state_dir: Dir.mktmpdir, session_class: loader)

        expect(read(app, "").last["display_refs"]).to eq(refs)
        expect(read(app, "?tail=1").last["display_refs"]).to eq(refs)
      end

      it "drops what isn't valid any more: a script URL, a relative path, the 201st ref" do
        bad = jira.merge("match" => "x", "actions" => [{ "id" => "a", "label" => "A", "url" => "javascript:alert(1)" }])
        relative = file.merge("target" => { "path" => "lib/a.rb" })
        many = Array.new(201) { |i| { "match" => "J-#{i}", "kind" => "issue", "target" => { "id" => "J-#{i}" } } }
        live["snapshot"]["messages"].last["display_refs"] = [jira, bad, relative]
        expect(live_read("?tail=1").last["display_refs"]).to eq([jira])

        live["snapshot"]["messages"].last["display_refs"] = many
        expect(live_read("?tail=1").last["display_refs"].length).to eq(200)
      end

      it "drops a stored file ref outside the session's folder from a read that knows the folder" do
        outside = file.merge("target" => { "path" => "/elsewhere/a.rb" })
        live["snapshot"]["messages"].last["display_refs"] = [jira, outside]

        expect(live_read("").last["display_refs"]).to eq([jira])
        expect(live_read("?parts=1").last["display_refs"]).to eq([jira])
      end

      # The live tail reads no session file: the folder is the hub's (its
      # session list entry), as the card shows it.
      it "drops one from the live tail too, the folder taken from the hub's session list" do
        outside = file.merge("target" => { "path" => "/elsewhere/a.rb" })
        live["snapshot"]["messages"].last["display_refs"] = [jira, file, outside]
        hub = instance_double(Samagotchi::Web::SessionHub, working_directory: Dir.pwd)
        app = build_app(state_dir: Dir.mktmpdir, hub: hub)
        stub_worker(app, live)
        expect(StubSessionLoader).not_to receive(:load)

        expect(read(app, "?tail=1").last["display_refs"]).to eq([jira, file])
        expect(hub).to have_received(:working_directory).with("s1")
      end

      # The worker's tail names the folder: no hub needed (a session the hub
      # hasn't seen yet), and the hub's entry isn't asked.
      it "drops one from the live tail by the folder the worker's tail names, with no hub" do
        outside = file.merge("target" => { "path" => "/elsewhere/a.rb" })
        live["snapshot"]["messages"].last["display_refs"] = [jira, file, outside]
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, live)
        allow(app).to receive(:bridge_get).with("s1", "tail")
                                          .and_return([200, tail_from(live).merge("working_directory" => Dir.pwd)])
        expect(StubSessionLoader).not_to receive(:load)

        expect(read(app, "?tail=1").last["display_refs"]).to eq([jira, file])
      end

      # Neither the worker's tail (an older worker's) nor a hub names the
      # folder: the session file's, as the full read takes it.
      it "drops one from the live tail by the session file's folder when neither the worker nor a hub names it" do
        outside = file.merge("target" => { "path" => "/elsewhere/a.rb" })
        live["snapshot"]["messages"].last["display_refs"] = [jira, file, outside]
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, live)

        expect(read(app, "?tail=1").last["display_refs"]).to eq([jira, file])
      end

      it "drops every file ref from the live tail when no folder is known at all, the rest kept" do
        live["snapshot"]["messages"].last["display_refs"] = [jira, file]
        loader = Class.new(StubSessionLoader) do
          define_singleton_method(:load) { |_id, state_dir: nil| raise ArgumentError, "Session file corrupted" }
        end
        app = build_app(state_dir: Dir.mktmpdir, session_class: loader)
        stub_worker(app, live)

        expect(read(app, "?tail=1").last["display_refs"]).to eq([jira])
      end

      it "takes the worker's folder over the hub's entry" do
        outside = file.merge("target" => { "path" => "/elsewhere/a.rb" })
        live["snapshot"]["messages"].last["display_refs"] = [jira, file, outside]
        hub = instance_double(Samagotchi::Web::SessionHub, working_directory: "/elsewhere")
        app = build_app(state_dir: Dir.mktmpdir, hub: hub)
        stub_worker(app, live)
        allow(app).to receive(:bridge_get).with("s1", "tail")
                                          .and_return([200, tail_from(live).merge("working_directory" => Dir.pwd)])

        expect(read(app, "?tail=1").last["display_refs"]).to eq([jira, file])
        expect(hub).not_to have_received(:working_directory)
      end

      it "still shows the conversation when the stored refs are junk (no refs on that message)" do
        ["junk", [42, { "kind" => nil }]].each do |junk|
          live["snapshot"]["messages"].last["display_refs"] = junk
          messages = live_read("")
          expect(messages.map { |m| m["content"] }).to eq(["q", "earlier", "q2", "see JIRA-1 in a.rb:3"])
          expect(messages.last).not_to have_key("display_refs")
        end
      end
    end

    describe "?tail=1 (the page's re-read at the end of a turn)" do
      let(:live) do
        { "snapshot" => { "messages" => [
          { "role" => "system", "content" => "sys" },
          { "role" => "user", "content" => "first" },
          { "role" => "model", "content" => "old *answer*" },
          { "role" => "user", "content" => "second" },
          { "role" => "model", "content" => "let me look" },
          { "role" => "tool_response", "content" => "raw" },
          { "role" => "model", "content" => "<think>hm</think>see [x](https://example.test)" }
        ], "recap" => "We did things.", "queued" => [{ "prompt" => "next" }], "event_id" => "40-e1" },
          "session_state_snapshot" => { "status" => "idle", "event_seq" => 40, "model_name" => "Qwen3-14B",
                                        "used_memory_names" => ["project:notes"],
                                        "prompt_notes" => [{ "name" => "model_notes_qwen", "scope" => "system",
                                                             "chars" => 40, "digest" => "0123456789ab" }] } }
      end

      it "answers the session, the timing and the last assistant message only, rendered" do
        manager = FakeResponsesManager.new(responses: %w[one two])
        app = build_app(manager: manager, state_dir: Dir.mktmpdir, markdown: true)
        stub_worker(app, live)
        allow(manager).to receive(:read_responses).and_call_original

        status, _headers, body = app.call(env_for("/api/sessions/s1?tail=1"))

        expect(status).to eq(200)
        payload = JSON.parse(body.first)
        expect(payload.keys).to contain_exactly("tail", "session", "messages", "markdown_warning", "markdown_tip", "capabilities",
                                                "editor_url", "timing")
        expect(payload["tail"]).to be(true)
        expect(payload["capabilities"]).to eq("display" => true, "editor" => false)
        expect(payload["messages"].size).to eq(1)
        expect(payload["messages"].first).to include("role" => "assistant", "content" => "see [x](https://example.test)")
        expect(payload["messages"].first["html"]).to include('href="https://example.test"')
        # What the page reads of the session, from the worker (no file read).
        expect(payload["session"]).to eq("id" => "s1", "status" => "idle", "used_memory_names" => ["project:notes"],
                                         "prompt_notes" => [{ "name" => "model_notes_qwen", "scope" => "system",
                                                              "chars" => 40, "digest" => "0123456789ab" }])
        expect(payload["timing"]).to include("turn_records", "tool_records")
        # The responses file is the full answer's alone.
        expect(manager).not_to have_received(:read_responses)
      end

      it "renders only that one message, not the whole history" do
        app = build_app(state_dir: Dir.mktmpdir, markdown: true)
        stub_worker(app, live)
        renderer = app.instance_variable_get(:@markdown_renderer)
        allow(renderer).to receive(:render).and_call_original

        app.call(env_for("/api/sessions/s1?tail=1"))

        expect(renderer).to have_received(:render).once
      end

      it "a turn with no answer (canceled): the answer before it, as the full list's last one" do
        live["snapshot"]["messages"] << { "role" => "user", "content" => "third" }
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, live)

        payload = JSON.parse(app.call(env_for("/api/sessions/s1?tail=1"))[2].first)

        expect(payload["messages"].map { |m| m["content"] }).to eq(["see [x](https://example.test)"])
      end

      it "a stopped session's model notes come from its file (the info bar's notes chip)" do
        loader = Class.new(StubSessionLoader) do
          def self.load(id, state_dir: nil)
            super.tap { |s| s.prompt_notes = [{ "name" => "model_notes_a", "scope" => "project", "chars" => 5, "digest" => "d" }] }
          end
        end
        payload = JSON.parse(build_app(state_dir: Dir.mktmpdir, session_class: loader).call(env_for("/api/sessions/s1?tail=1"))[2].first)

        expect(payload.dig("session", "prompt_notes")).to eq([{ "name" => "model_notes_a", "scope" => "project", "chars" => 5,
                                                                "digest" => "d" }])
      end

      it "no answer yet: no messages; a stopped session reads its file" do
        loader = Class.new(StubSessionLoader) do
          def self.load(id, state_dir: nil)
            super.tap { |s| s.messages = [{ role: "user", content: "hello" }] }
          end
        end
        app = build_app(state_dir: Dir.mktmpdir, session_class: loader)
        expect(JSON.parse(app.call(env_for("/api/sessions/s1?tail=1"))[2].first)["messages"]).to eq([])

        payload = JSON.parse(build_app(state_dir: Dir.mktmpdir).call(env_for("/api/sessions/s1?tail=1"))[2].first)
        expect(payload["messages"]).to eq([{ "role" => "assistant", "content" => "hi there" }])
      end

      describe "from the worker's light GET tail" do
        let(:app) { build_app(state_dir: Dir.mktmpdir) }
        let(:snapshot_reply) { [200, live] }

        def read(query) = JSON.parse(app.call(env_for("/api/sessions/s1#{query}"))[2].first)

        it "reads no session file on the live paths (?tail=1, ?cards=1), only stats it" do
          stub_worker(app, live)
          expect(StubSessionLoader).not_to receive(:load)
          expect(StubSessionLoader).to receive(:exist?).twice.and_call_original

          expect(read("?tail=1")["messages"].map { |m| m["content"] }).to eq(["see [x](https://example.test)"])
          expect(read("?cards=1")).to eq("cards" => [])
          expect(app).not_to have_received(:bridge_get_json)
        end

        it "carries the worker's thinking summary, including its failed model-list mapping" do
          thinking = { "level" => "max", "own" => "max", "levels" => %w[off high],
                       "runs_at" => { "max" => "high" }, "why" => "failed" }
          live["session_state_snapshot"]["thinking"] = thinking
          stub_worker(app, live)
          expect(StubSessionLoader).not_to receive(:load)

          expect(read("?tail=1").dig("session", "thinking")).to eq(thinking)
        end

        it "leaves thinking out when the worker has no summary or it is not a hash" do
          stub_worker(app, live)
          expect(StubSessionLoader).not_to receive(:load)

          expect(read("?tail=1")["session"]).not_to have_key("thinking")
          [nil, "invalid"].each do |value|
            live["session_state_snapshot"]["thinking"] = value
            expect(read("?tail=1")["session"]).not_to have_key("thinking")
          end
        end

        it "an older worker without the route (404 not_found): its GET snapshot, in the same shape" do
          allow(app).to receive(:bridge_get).with("s1", "tail").and_return([404, { "error" => "not_found", "path" => "/session/s1/tail" }])
          allow(app).to receive(:bridge_get).with("s1", "snapshot").and_return(snapshot_reply)
          live["snapshot"]["cards"] = [{ "type" => "hook_notice", "text" => "saved" }]
          expect(StubSessionLoader).not_to receive(:load)

          payload = read("?tail=1")
          expect(payload["messages"].map { |m| m["content"] }).to eq(["see [x](https://example.test)"])
          expect(payload["session"]).to include("id" => "s1", "status" => "idle", "used_memory_names" => ["project:notes"])
          expect(payload.dig("session", "prompt_notes").map { |note| note["name"] }).to eq(["model_notes_qwen"])
          expect(read("?cards=1")["cards"]).to eq([{ "type" => "hook_notice", "text" => "saved" }])
        end

        {
          "a 500" => [500, { "error" => "bridge_error" }],
          "a timeout or a refused connect" => [nil, nil],
          "another session's worker (404 unknown_session)" => [404, { "error" => "unknown_session" }]
        }.each do |what, reply|
          it "#{what}: the disk, with no second try at the worker" do
            allow(app).to receive(:bridge_get).with("s1", "tail").and_return(reply)
            allow(app).to receive(:bridge_get).with("s1", "snapshot").and_return(snapshot_reply)

            # StubSessionLoader's file: its answer, not the worker's.
            expect(read("?tail=1")["messages"]).to eq([{ "role" => "assistant", "content" => "hi there" }])
            expect(read("?cards=1")).to eq("cards" => [])
            expect(app).not_to have_received(:bridge_get).with("s1", "snapshot")
          end
        end

        it "no worker: the disk" do
          expect(read("?tail=1")["messages"]).to eq([{ "role" => "assistant", "content" => "hi there" }])
          expect(read("?tail=1")["session"]).to eq("id" => "s1", "status" => "idle", "used_memory_names" => [],
                                                   "prompt_notes" => [], "prompt_parts" => [])
        end

        it "an unknown session id: 404, live or not" do
          gone = Class.new(StubSessionLoader) { def self.exist?(_id, state_dir: nil) = false }
          app = build_app(state_dir: Dir.mktmpdir, session_class: gone)
          stub_worker(app, live)

          %w[?tail=1 ?cards=1].each do |query|
            expect(app.call(env_for("/api/sessions/s1#{query}"))[0]).to eq(404)
          end
          expect(app).not_to have_received(:bridge_get)
        end

        it "forwards ?turn_id= to the worker; the disk path picks that turn's answer too" do
          allow(app).to receive(:bridge_get).with("s1", "tail?turn_id=t%2F1")
                                            .and_return([200, tail_from(live).merge("answer" => { "role" => "model", "content" => "A's" })])
          expect(read("?tail=1&turn_id=t/1")["messages"].map { |m| m["content"] }).to eq(["A's"])

          loader = Class.new(StubSessionLoader) do
            def self.load(id, state_dir: nil)
              super.tap do |s|
                s.messages = [{ role: "user", content: "a", turn_id: "tA" }, { role: "assistant", content: "answer A" },
                              { role: "user", content: "b", turn_id: "tB" }, { role: "assistant", content: "answer B" }]
              end
            end
          end
          disk = build_app(state_dir: Dir.mktmpdir, session_class: loader)
          expect(JSON.parse(disk.call(env_for("/api/sessions/s1?tail=1&turn_id=tA"))[2].first)["messages"].map { |m| m["content"] })
            .to eq(["answer A"])
        end
      end

      it "without tail the answer stays full" do
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, live)

        payload = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)

        expect(payload).not_to have_key("tail")
        expect(payload["messages"].size).to eq(5)
        expect(payload).to include("history", "recap", "queued", "last_event_id")
      end
    end

    describe "cards (the worker's snapshot[:cards])" do
      let(:live) do
        { "snapshot" => { "messages" => [], "cards" => [
          { "type" => "card", "id" => "c1", "source" => "b", "title" => "Hi", "body" => "some **bold** <b>x</b>",
            "level" => "info", "actions" => [{ "label" => "Again", "command" => "/hello again" }],
            "in_turn" => false, "turns_since" => 0, "current" => false },
          { "type" => "card", "id" => "c2", "source" => "b", "title" => "Empty", "body" => "", "level" => "warn",
            "actions" => [], "in_turn" => true, "turns_since" => 1, "current" => false },
          { "type" => "hook_notice", "hook" => "plugin.rb (bundle b)", "text" => "saved", "level" => "info",
            "in_turn" => false, "turns_since" => 0, "current" => false }
        ] }, "session_state_snapshot" => { "status" => "idle", "event_seq" => 9 } }
      end

      def cards_of(app, path)
        stub_worker(app, live)
        JSON.parse(app.call(env_for(path))[2].first)
      end

      it "hands out each card's body rendered as markdown when the renderer is on; notices as they are" do
        cards = cards_of(build_app(state_dir: Dir.mktmpdir, markdown: true), "/api/sessions/s1")["cards"]

        expect(cards.map { |c| c["id"] || c["type"] }).to eq(%w[c1 c2 hook_notice])
        expect(cards[0]["body_html"]).to include("<strong>bold</strong>")
        expect(cards[0]["body_html"]).not_to include("<b>x</b>")
        expect(cards[0]["actions"]).to eq([{ "label" => "Again", "command" => "/hello again" }])
        expect(cards[1]["body_html"]).to eq("")
        expect(cards[2]).not_to have_key("body_html")
      end

      it "hands out the escaped text in a <pre> without markdown" do
        cards = cards_of(build_app(state_dir: Dir.mktmpdir), "/api/sessions/s1")["cards"]
        expect(cards[0]["body_html"]).to eq("<pre>some **bold** &lt;b&gt;x&lt;/b&gt;</pre>")
      end

      it "answers ?cards=1 with the cards alone (the page's re-read when a card arrives)" do
        payload = cards_of(build_app(state_dir: Dir.mktmpdir), "/api/sessions/s1?cards=1")
        expect(payload.keys).to eq(["cards"])
        expect(payload["cards"].size).to eq(3)
      end

      it "is empty without a live worker that saved none" do
        app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
        expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["cards"]).to eq([])
      end

      it "without a live worker, hands out the ones the last worker saved in the session's folder, rendered the same" do
        state_dir = Dir.mktmpdir
        store = Samagotchi::Bridge::CardStore.new(path: File.join(state_dir, "s1", Samagotchi::Bridge::CardStore::FILE))
        store.call({ type: :turn_started, turn_id: "t1" })
        store.call({ type: :generation_started, iteration: 3 })
        store.call({ type: :hook_notice, hook: "loop-guard", text: "loop: repeated, denied", level: :warn })
        store.call({ type: :card, id: "stop", source: "loop-guard", title: "Stopped", body: "some **bold**", level: :warn,
                     actions: [], in_turn: true })
        store.call({ type: :turn_canceled })
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
        session.messages = [{ role: "user", content: "hello", turn_id: "t1" }, { role: "assistant", content: "hi" }]
        allow(StubSessionLoader).to receive(:load).and_return(session)
        app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, markdown: true)

        cards = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["cards"]

        expect(cards.map { |c| c["type"] }).to eq(%w[hook_notice card])
        expect(cards[0]).to include("text" => "loop: repeated, denied", "in_turn" => true, "iteration" => 3,
                                    "turns_since" => 0, "current" => false)
        expect(cards[1]).to include("id" => "stop", "turns_since" => 0, "current" => false)
        expect(cards[1]["body_html"]).to include("<strong>bold</strong>")
      ensure
        FileUtils.rm_rf(state_dir) if state_dir
      end

      it "places version 2 cards from a stopped session; an old version 1 file shows none" do
        state_dir = Dir.mktmpdir
        path = File.join(state_dir, "s1", Samagotchi::Bridge::CardStore::FILE)
        store = Samagotchi::Bridge::CardStore.new(path: path)
        card = { type: :card, id: "c1", source: "b", title: "T", body: "some **bold**", level: :info, actions: [], in_turn: false }
        store.call({ type: :turn_started, turn_id: "t1" })
        store.call({ type: :turn_completed })
        store.call(card)
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
        session.messages = [{ role: "user", content: "one", turn_id: "t1" }, { role: "assistant", content: "a" },
                            { role: "user", content: "two", turn_id: "t2" }, { role: "assistant", content: "b" }]
        allow(StubSessionLoader).to receive(:load).and_return(session)
        app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir, markdown: true)

        expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["cards"].first).to include("id" => "c1", "turns_since" => 1)
        bodies = JSON.parse(app.call(env_for("/api/sessions/s1?cards=1"))[2].first)["cards"].first
        expect(bodies["body_html"]).to include("<strong>bold</strong>")
        expect(bodies).not_to have_key("turns_since")

        File.write(path, JSON.generate({ version: 1, turns: 3, entries: [{ type: "card", id: "old", in_turn: false, turns: 1 }] }))
        expect(JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["cards"]).to eq([])
      ensure
        FileUtils.rm_rf(state_dir) if state_dir
      end

      # #live_or_saved: a live worker's missing value is its answer, not a
      # reason to read the server's (the saved cards, the bridge's seq).
      it "with a live worker that names no cards nor event_seq, hands out none (no fallback to the saved ones)" do
        app = build_app(state_dir: Dir.mktmpdir)
        live["snapshot"].delete("cards")
        live["session_state_snapshot"].delete("event_seq")
        allow(app).to receive(:saved_cards).and_return([{ "type" => "hook_notice", "text" => "saved" }])
        allow(app).to receive(:bridge_event_seq).and_return(99)

        payload = cards_of(app, "/api/sessions/s1")

        expect(payload["cards"]).to eq([])
        expect(payload["last_event_seq"]).to be_nil
        expect(app).not_to have_received(:saved_cards)
        expect(app).not_to have_received(:bridge_event_seq)
      end
    end

    # What each step did (MessageParts) is the participant review's
    # (messages_for_display with parts: true); the owner's show draws every
    # finished turn from a drawing: its items are stamped, without parts, a
    # text-less step kept as an empty item.
    describe "a step's parts (the participant review's) and the owner show's steps" do
      let(:live) do
        { "snapshot" => { "messages" => [
          { "role" => "system", "content" => "sys" },
          { "role" => "user", "content" => "check" },
          { "role" => "model", "content" => "<think>look</think>\nLet me look.\n<tool_call>\n<function=execute>\n" \
                                             "<parameter=command>\nls\n</parameter>\n</function>\n</tool_call>" },
          { "role" => "tool_response", "content" => "[execute]\na.txt" },
          { "role" => "model", "content" => "",
            "tool_calls" => [{ "id" => "c1", "name" => "read", "arguments" => { "path" => "a.txt" } }] },
          { "role" => "tool_response", "content" => "[read]\nhello", "tool_call_id" => "c1" },
          { "role" => "model", "content" => "<think>done</think>It says **hello**." }
        ] }, "session_state_snapshot" => { "status" => "idle", "event_seq" => 9 } }
      end

      def payload_for(app, path)
        stub_worker(app, live)
        JSON.parse(app.call(env_for(path))[2].first)
      end

      # Of messages as a file has them; as JSON has the items, the way a payload carries them.
      def parts_of(app, messages, cwd: Dir.pwd)
        JSON.parse(JSON.generate(app.send(:messages_for_display, Samagotchi::SessionMessages.restore(messages), parts: true, cwd: cwd)))
      end

      it "hands each assistant message its parts and keeps a text-less step" do
        steps = parts_of(build_app(state_dir: Dir.mktmpdir, markdown: true), live["snapshot"]["messages"]).select { |m| m["role"] == "assistant" }
        expect(steps.map { |m| m["content"] }).to eq(["Let me look.", "", "It says **hello**."])
        expect(steps.map { |m| m["parts"] }).to eq([
          { "thinking" => "look", "tools" => [{ "tool" => "execute", "params" => 'command="ls"', "title" => "ls", "view" => { "command" => "ls", "steps" => [{ "text" => "ls" }] },
                                                "output" => "[execute]\na.txt" }] },
          { "tools" => [{ "tool" => "read", "params" => 'path="a.txt"', "title" => "a.txt",
                          "ref" => { "kind" => "file", "path" => File.join(Dir.pwd, "a.txt") }, "output" => "[read]\nhello" }] },
          { "thinking" => "done" }
        ])
        # Nothing to render for the text-less step.
        expect(steps[1]).not_to have_key("html")
        expect(steps[2]["html"]).to include("<strong>hello</strong>")
      end

      it "titles a file call relative to the session's working directory" do
        # A short working directory of its own: the params line is cut at the preview limit, so
        # one built from Dir.pwd fails in a checkout with a long path.
        loader = Class.new(StubSessionLoader) do
          def self.load(id, state_dir: nil) = super.tap { |s| s.working_directory = "/work/proj" }
        end
        app = build_app(state_dir: Dir.mktmpdir, session_class: loader)
        messages = [{ "role" => "user", "content" => "check" },
                    { "role" => "model", "content" => "", "tool_calls" => [{ "id" => "c1", "name" => "read",
                                                                             "arguments" => { "path" => "/work/proj/lib/x.rb" } }] },
                    { "role" => "tool_response", "content" => "[read]\nx", "tool_call_id" => "c1" }]
        expect(parts_of(app, messages, cwd: "/work/proj").last["parts"]["tools"].first).to include("title" => "lib/x.rb",
                                                                                                   "params" => %(path="/work/proj/lib/x.rb"))
      end

      it "the owner's show (any query): no parts, the text-less step an empty item, every item stamped with its turn" do
        ["", "?parts=1"].each do |query|
          shown = payload_for(build_app(state_dir: Dir.mktmpdir), "/api/sessions/s1#{query}")["messages"]

          expect(shown.map { |m| m.except("drawn", "ref") }).to eq([
            { "role" => "user", "content" => "check" },
            { "role" => "assistant", "content" => "Let me look." },
            { "role" => "assistant", "content" => "" },
            { "role" => "assistant", "content" => "It says **hello**." }
          ])
          expect(shown.map { |m| m["drawn"] }.uniq.size).to eq(1)
        end
      end

      # One rule (MessageParts.something?) for both: a step the review shows
      # with its parts is one the owner keeps, and one it drops the owner drops.
      it "keeps the same text-less steps in the owner's show as in the participant review" do
        app = build_app(state_dir: Dir.mktmpdir)
        steps = [{ "role" => "model", "content" => "", "thinking" => "hm" },
                 { "role" => "model", "content" => "", "tool_calls" => [{ "id" => "c1", "name" => "read", "arguments" => "{}" }] },
                 { "role" => "model", "content" => "<think>look</think>" },
                 { "role" => "model", "content" => " ", "thinking" => "" },
                 { "role" => "model", "content" => "", "tool_calls" => [] }]
        steps.each do |step|
          messages = Samagotchi::SessionMessages.restore([{ "role" => "user", "content" => "go", "turn_id" => "t1" }, step])
          review = app.send(:messages_for_display, messages, parts: true, markdown: false).count { |m| m[:role] == "assistant" }
          owner = app.send(:messages_for_display, messages, markdown: false, drawings: []).count { |m| m[:role] == "assistant" }
          expect([owner, review]).to eq([review, review]), "step #{step.inspect}"
        end
      end

      it "draws a turn with no answer from its note's marker: the empty steps, then the notice; never the note" do
        note = JSON.parse(JSON.generate(Samagotchi::TurnNote.empty(retries: 1, steps: [
          { role: "model", content: "<think>first</think>" }, { role: "model", content: "", thinking: "second" }
        ])))
        empty = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }, note] },
                  "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, empty)

        turn = parts_of(app, empty["snapshot"]["messages"])
        chat = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["messages"]

        expect(turn).to eq([{ "role" => "user", "content" => "hi" },
                            { "role" => "assistant", "content" => "", "parts" => { "thinking" => "first" } },
                            { "role" => "assistant", "content" => "", "parts" => { "thinking" => "second" } },
                            { "role" => "empty_answer", "content" => "", "retries" => 1 }])
        expect(chat.map { |m| m.except("drawn", "ref") }).to eq([{ "role" => "user", "content" => "hi" },
                                                                 { "role" => "assistant", "content" => "" }, { "role" => "assistant", "content" => "" },
                                                                 { "role" => "empty_answer", "content" => "", "retries" => 1 }])
      end

      it "hands a refused turn's notice item its refusal" do
        note = JSON.parse(JSON.generate(Samagotchi::TurnNote.empty(refusal: { category: "cyber" })))
        refused = { "snapshot" => { "messages" => [{ "role" => "user", "content" => "hi" }, note] },
                    "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, refused)

        chat = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["messages"]

        expect(chat.last.except("drawn")).to eq("role" => "empty_answer", "content" => "", "retries" => 0, "refusal" => { "category" => "cyber" })
      end

      it "hands out the thinking an api: openai step saved; the chat view's messages don't carry it" do
        openai = { "snapshot" => { "messages" => [
          { "role" => "user", "content" => "check" },
          { "role" => "model", "content" => "", "thinking" => "run it",
            "tool_calls" => [{ "id" => "c1", "name" => "execute", "arguments" => { "command" => "true" } }] },
          { "role" => "tool_response", "content" => "[execute]\n", "tool_call_id" => "c1" },
          { "role" => "model", "content" => "Passed.", "thinking" => "it passed" }
        ] }, "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } }
        app = build_app(state_dir: Dir.mktmpdir)
        stub_worker(app, openai)

        turn = parts_of(app, openai["snapshot"]["messages"])
        chat = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first)["messages"]

        expect(turn.filter_map { |m| m.dig("parts", "thinking") }).to eq(["run it", "it passed"])
        expect(chat.map { |m| m.except("drawn", "ref") }).to eq([{ "role" => "user", "content" => "check" }, { "role" => "assistant", "content" => "" },
                                                                 { "role" => "assistant", "content" => "Passed." }])
      end

      it "the turn-end tail stays light (no parts)" do
        payload = payload_for(build_app(state_dir: Dir.mktmpdir), "/api/sessions/s1?tail=1&parts=1")

        expect(payload["messages"]).to eq([{ "role" => "assistant", "content" => "It says **hello**." }])
      end
    end

    it "shows a failed turn whose prompt went back to the user (failed_turn), until the next prompt" do
      state_dir = Dir.mktmpdir
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.last_prompt = "Say pong"
      session.messages = [Samagotchi::TurnNote.failed("HTTP 500: boom", restored: true)]
      session.save(state_dir: state_dir)
      app = described_class.new(manager: Samagotchi::SessionManager, session_class: Samagotchi::Session,
                                state_dir: state_dir, bridge_wait_timeout: 0)
      read = -> { JSON.parse(app.call(env_for("/api/sessions/#{session.id}"))[2].first) }

      expect(read.call).to include("messages" => [], "failed_turn" => { "prompt" => "Say pong", "summary" => "HTTP 500: boom" })

      session.messages += [{ role: "user", content: "Say pong" }, { role: "model", content: "PONG" }]
      session.save(state_dir: state_dir)
      expect(read.call["failed_turn"]).to be_nil
    ensure
      FileUtils.rm_rf(state_dir)
    end

    it "has no saved recap for a session without one" do
      payload = JSON.parse(build_app(state_dir: Dir.mktmpdir).call(env_for("/api/sessions/s1"))[2].first)
      expect(payload["saved_recap"]).to be_nil
    end

    it "includes persisted timing details without failing when analytics are absent" do
      state_dir = Dir.mktmpdir
      timing_dir = File.join(state_dir, "s1")
      FileUtils.mkdir_p(timing_dir)
      File.write(
        File.join(timing_dir, "analytics.json"),
        JSON.generate(
          started_at: "2026-09-21T10:00:00.000Z",
          last_activity_at: "2026-09-21T10:00:03.000Z",
          turn_records: [{ id: "turn-1", duration_ms: 3000, status: "completed" }],
          tool_records: [{ id: "tool-1", duration_ms: 50, tool: "read" }]
        )
      )
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)

      status, _headers, body = app.call(env_for("/api/sessions/s1"))

      expect(status).to eq(200)
      timing = JSON.parse(body.first).fetch("timing")
      expect(timing["session_duration_ms"]).to eq(3000)
      expect(timing["turn_records"]).to include(hash_including("id" => "turn-1"))
      expect(timing["tool_records"]).to include(hash_including("id" => "tool-1"))
      expect(timing).to include("context" => nil, "tokens" => nil, "memory_index" => nil, "model_segments" => [])
    end

    it "marks previously flagged auto-allows in the returned tool records" do
      state_dir = Dir.mktmpdir
      log = Samagotchi::SystemOne::Log.new(dir: Samagotchi::Guardrails::Approvals.dir_for(state_dir))
      judgment_id = log.judgment("session_id" => "s1", "decision" => "auto", "rule" => "git-push", "p" => 0.97)
      log.label(judgment_id, "should_have_asked")
      foreign_id = log.judgment("session_id" => "other", "decision" => "auto", "rule" => "git-push", "p" => 0.97)
      log.label(foreign_id, "should_have_asked")
      missing_label_id = log.judgment("session_id" => "s1", "decision" => "auto", "rule" => "git-push", "p" => 0.97)
      timing_dir = File.join(state_dir, "s1")
      FileUtils.mkdir_p(timing_dir)
      File.write(File.join(timing_dir, "analytics.json"), JSON.generate(
        tool_records: [
          { turn_id: "turn-1", iteration: 1, call_index: 1,
            guardrail: { rule: "git-push", p: 0.97, judgment_id: judgment_id } },
          { turn_id: "turn-1", iteration: 1, call_index: 2,
            guardrail: { rule: "git-push", p: 0.97, judgment_id: foreign_id } },
          { turn_id: "turn-1", iteration: 1, call_index: 3,
            guardrail: { rule: "git-push", p: 0.97, judgment_id: missing_label_id } }
        ]
      ))
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)
      allow(app).to receive(:bridge_get_json).with("s1", "state").and_return(nil)
      allow(Samagotchi::SystemOne::Log).to receive(:new).with(dir: log.dir).and_return(log)
      expect(log).to receive(:entries).once.and_call_original

      status, _headers, body = app.call(env_for("/api/sessions/s1?timing=1"))

      expect(status).to eq(200)
      records = JSON.parse(body.first).dig("timing", "tool_records")
      expect(records.map { |record| record.dig("guardrail", "should_have_asked") })
        .to eq([true, nil, nil])
    end

    # The ctx meter's value on load: a stopped session's saved context.
    it "passes the saved context and token sums through in the timing" do
      state_dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(state_dir, "s1"))
      context = { "used_tokens" => 350, "window_tokens" => 4096, "window_source" => "server", "source" => "server",
                  "at" => "2026-09-21T10:00:03.000Z" }
      tokens = { "prompt_sum" => 900, "completion_sum" => 80, "source" => "server" }
      memory_index = { "system" => { "tokens" => 1997, "lines" => 54 }, "project" => { "tokens" => 1394, "lines" => 35 } }
      segments = [{ "model_ref" => "a:one", "turns" => 1 }, { "model_ref" => "b:two", "turns" => 2 }]
      File.write(File.join(state_dir, "s1", "analytics.json"),
                 JSON.generate(context: context, tokens: tokens, memory_index: memory_index, model_segments: segments))
      app = build_app(manager: FakeResponsesManager.new, state_dir: state_dir)

      timing = JSON.parse(app.call(env_for("/api/sessions/s1"))[2].first).fetch("timing")

      expect(timing).to include("context" => context, "tokens" => tokens, "memory_index" => memory_index,
                                "model_segments" => segments)
    end

    # A live worker's metrics carry only its recent records (the newest
    # turn's and unsaved ones); the full history is analytics.json.
    describe "merging the live recent records with the saved history" do
      let(:state_dir) { Dir.mktmpdir }
      let(:app) { build_app(manager: FakeResponsesManager.new, state_dir: state_dir) }

      def turn(n) = { "id" => "t#{n}", "status" => "completed", "duration_ms" => n * 100 }
      def tool(n, i) = { "id" => "t#{n}:1:#{i}", "turn_id" => "t#{n}", "tool" => "read", "duration_ms" => i }

      def save(turns)
        FileUtils.mkdir_p(File.join(state_dir, "s1"))
        File.write(File.join(state_dir, "s1", "analytics.json"),
                   JSON.generate(started_at: "2026-10-03T10:00:00.000Z", turn_records: turns.map { |n| turn(n) },
                                 tool_records: turns.flat_map { |n| [tool(n, 1), tool(n, 2)] }))
      end

      def live_with(turns, count: 3, **extra)
        metrics = { "started_at" => "2026-10-03T10:00:00.000Z", "turns" => count,
                    "turn_records" => turns.map { |n| turn(n) },
                    "tool_records" => turns.flat_map { |n| [tool(n, 1), tool(n, 2)] } }.merge(extra.transform_keys(&:to_s))
        state = { "status" => "idle", "event_seq" => 9, "metrics" => metrics }
        stub_worker(app, "snapshot" => { "messages" => [] }, "session_state_snapshot" => state)
        allow(app).to receive(:bridge_get_json).with("s1", "state").and_return("session_state_snapshot" => state)
      end

      def timing(query = "") = JSON.parse(app.call(env_for("/api/sessions/s1#{query}"))[2].first).fetch("timing")
      def ids(records) = records.map { |r| r["id"] }

      it "appends the live turn the file doesn't hold yet, in order (show and ?timing=1)" do
        save([1, 2])
        live_with([3])

        ["", "?timing=1"].each do |query|
          expect(timing(query)["turn_records"].map { |r| r["id"] }).to eq(%w[t1 t2 t3])
          expect(timing(query)["tool_records"].map { |r| r["id"] })
            .to eq(%w[t1:1:1 t1:1:2 t2:1:1 t2:1:2 t3:1:1 t3:1:2])
        end
      end

      # The live rows replace the saved ones whole: an empty live list (one
      # model now) is an answer too.
      it "sends the live worker's model_segments over the saved ones (show and ?timing=1)" do
        save([1, 2])
        File.write(File.join(state_dir, "s1", "analytics.json"),
                   JSON.generate(turn_records: [turn(1)], model_segments: [{ "model_ref" => "old:one" }]))
        live_with([3], model_segments: [{ "model_ref" => "a:one" }, { "model_ref" => "b:two" }])

        ["", "?timing=1"].each do |query|
          expect(timing(query)["model_segments"].map { |row| row["model_ref"] }).to eq(%w[a:one b:two])
        end

        live_with([3], model_segments: [])
        expect(timing["model_segments"]).to eq([])
      end

      # The side requests' block, live over saved (as tokens), in the whole
      # timing and in a tail read's.
      it "sends the side block, the live worker's over the saved one, and the saved one without a worker" do
        saved_side = { "requests" => 1, "prompt_sum" => 100, "by_kind" => { "recap" => { "requests" => 1 } } }
        live_side = { "requests" => 2, "prompt_sum" => 400, "by_kind" => { "recap" => { "requests" => 1 }, "btw" => { "requests" => 1 } } }
        FileUtils.mkdir_p(File.join(state_dir, "s1"))
        File.write(File.join(state_dir, "s1", "analytics.json"),
                   JSON.generate(started_at: "2026-10-03T10:00:00.000Z", turn_records: [turn(1)], tool_records: [], side: saved_side))
        live_with([1], count: 1, side: live_side)

        ["", "?timing=1", "?tail=1&recent=1"].each { |query| expect(timing(query)["side"]).to eq(live_side), query }

        stub_worker(app, nil)
        allow(app).to receive(:bridge_get_json).with("s1", "state").and_return(nil)
        ["", "?timing=1", "?tail=1&recent=1"].each { |query| expect(timing(query)["side"]).to eq(saved_side), query }
      end

      it "keeps one copy of a turn both hold" do
        save([1, 2, 3])
        live_with([3])

        expect(timing["turn_records"].map { |r| r["id"] }).to eq(%w[t1 t2 t3])
        expect(timing["tool_records"].size).to eq(6)
      end

      it "reads the file alone without a live worker" do
        save([1, 2])
        stub_worker(app, nil)

        expect(timing["turn_records"].map { |r| r["id"] }).to eq(%w[t1 t2])
        expect(timing["tool_records"].size).to eq(4)
      end

      # A worker's turn checkpoint saves the running turn's record so far,
      # as a killed turn's (canceled, worker_stopped): while that worker
      # runs it, the page must not see it as a finished, canceled turn.
      it "leaves out the saved record of the turn the live worker is running (its checkpoint's)" do
        save([1, 2])
        File.write(File.join(state_dir, "s1", "analytics.json"),
                   JSON.generate(started_at: "2026-10-03T10:00:00.000Z",
                                 turn_records: [turn(1), turn(2), turn(3).merge("status" => "canceled",
                                                                                "cancellation_reason" => "worker_stopped")],
                                 tool_records: [tool(1, 1), tool(3, 1)]))
        live_with([2], count: 2, "active_turn" => { "id" => "t3", "started_at" => "2026-10-03T10:09:00.000Z" })

        ["", "?timing=1"].each do |query|
          expect(ids(timing(query)["turn_records"])).to eq(%w[t1 t2]), query
          # The running turn's finished calls stay (the live ones carry them too).
          expect(ids(timing(query)["tool_records"])).to include("t3:1:1"), query
        end

        stub_worker(app, nil)
        allow(app).to receive(:bridge_get_json).with("s1", "state").and_return(nil)
        expect(ids(timing["turn_records"])).to eq(%w[t1 t2 t3])
      end

      it "counts the finished turns everywhere (turn_count): live, the running one not; on disk, the records" do
        save([1, 2])
        live_with([3], count: 4, "active_turn" => { "id" => "t4", "started_at" => "2026-10-03T10:09:00.000Z" })
        ["", "?tail=1", "?tail=1&recent=1", "?timing=1"].each { |query| expect(timing(query)["turn_count"]).to eq(3), query }

        stub_worker(app, nil)
        allow(app).to receive(:bridge_get_json).with("s1", "state").and_return(nil)
        ["", "?tail=1", "?tail=1&recent=1", "?timing=1"].each { |query| expect(timing(query)["turn_count"]).to eq(2), query }
      end

      describe "?tail=1 (with or without recent=1: the page merges by id)" do
        it "sends the worker's recent records only (the newest turn's) and the count, without reading analytics.json" do
          save([1, 2])
          live_with([3])
          expect(app).not_to receive(:read_analytics)

          t = timing("?tail=1&recent=1")
          expect(ids(t["turn_records"])).to eq(%w[t3])
          expect(ids(t["tool_records"])).to eq(%w[t3:1:1 t3:1:2])
          expect(t).to include("turn_count" => 3, "started_at" => "2026-10-03T10:00:00.000Z")
          expect(t.keys).to include("session_duration_ms", "active_turn", "active_tools", "context", "tokens", "last_activity_at")
        end

        it "sends every unsaved turn a worker holds (a failed persist)" do
          save([1])
          live_with([2, 3])

          expect(ids(timing("?tail=1&recent=1")["turn_records"])).to eq(%w[t2 t3])
        end

        it "trims an older worker's full lists to the newest turn's" do
          live_with((1..25).to_a, count: 25)

          t = timing("?tail=1&recent=1")
          expect(ids(t["turn_records"])).to eq(%w[t25])
          expect(ids(t["tool_records"])).to eq(%w[t25:1:1 t25:1:2])
          expect(t["turn_count"]).to eq(25)
        end

        it "with no worker, trims the file's records to the newest turn's" do
          save([1, 2])
          stub_worker(app, nil)

          t = timing("?tail=1&recent=1")
          expect(ids(t["turn_records"])).to eq(%w[t2])
          expect(ids(t["tool_records"])).to eq(%w[t2:1:1 t2:1:2])
          expect(t["turn_count"]).to eq(2)
        end

        it "a tail read without recent=1 sends the recent records too (recent=1 is accepted, not needed)" do
          save([1, 2])
          live_with([3])
          expect(app).not_to receive(:read_analytics)

          expect(ids(timing("?tail=1")["turn_records"])).to eq(%w[t3])
          # session_duration_ms runs to now: the two reads may be 1 ms apart.
          expect(timing("?tail=1").except("session_duration_ms"))
            .to eq(timing("?tail=1&recent=1").except("session_duration_ms"))
        end
      end

      describe "?timing=1 (the page's merge came up short)" do
        it "is the whole timing from the worker's GET state and analytics.json, never its snapshot" do
          save([1, 2])
          live_with([3])
          expect(StubSessionLoader).not_to receive(:load)

          payload = JSON.parse(app.call(env_for("/api/sessions/s1?timing=1"))[2].first)
          expect(payload.keys).to eq(["timing"])
          expect(ids(payload["timing"]["turn_records"])).to eq(%w[t1 t2 t3])
          expect(payload["timing"]["tool_records"].size).to eq(6)
          expect(app).not_to have_received(:bridge_get_json).with("s1", "snapshot")
          expect(app).not_to have_received(:bridge_get)
        end

        it "reads the file alone without a worker; 404 for an unknown id" do
          save([1, 2])
          allow(app).to receive(:bridge_get_json).with("s1", "state").and_return(nil)
          expect(ids(timing("?timing=1")["turn_records"])).to eq(%w[t1 t2])

          gone = Class.new(StubSessionLoader) { def self.exist?(_id, state_dir: nil) = false }
          expect(build_app(state_dir: state_dir, session_class: gone).call(env_for("/api/sessions/s1?timing=1"))[0]).to eq(404)
        end
      end
    end
  end

  describe "POST /api/sessions (worker spawn)" do
    it "spawns the worker (bridge is always on) and reports the session" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)
      status, _headers, body = app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(201)
      expect(manager.spawn_calls.last[:prompt]).to eq("hi")
      expect(JSON.parse(body.first)).to include("id", "notice_lines" => [])
    end

    it "marks an explicit toolkit as chosen" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)
      status, = app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi","toolkit":"lean"}'))

      expect(status).to eq(201)
      expect(manager.spawn_calls.last.dig(:extra, :setup)).to have_attributes(toolkit_origin: "chosen")
    end

    # The id the first prompt's turn gets, so a remote chi send --new --wait
    # can name it (chi send --wait --turn T ID).
    it "reports the first turn's id, and none for an idle create" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)
      _status, _headers, body = app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi"}'))
      expect(JSON.parse(body.first)["first_turn_id"]).to eq("turn-1")

      _status, _headers, body = app.call(env_for("/api/sessions", method: "POST", body: '{"idle": true, "preview": "hi"}'))
      expect(JSON.parse(body.first)["first_turn_id"]).to be_nil
    end

    it "reports the bridge port once the worker bridge comes up" do
      manager = FakeResponsesManager.new
      app = described_class.new(manager: manager, session_class: StubSessionLoader, bridge_wait_timeout: 5)
      allow(app).to receive(:await_worker_link).and_return(link_at(4_321))
      status, _headers, body = app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(201)
      expect(JSON.parse(body.first)["bridge_port"]).to eq(4_321)
    end

    it "reports a null bridge_port when the bridge is not up by the deadline" do
      manager = FakeResponsesManager.new
      app = described_class.new(manager: manager, session_class: StubSessionLoader, bridge_wait_timeout: 0.3)
      allow(app).to receive(:await_worker_link).and_return(Samagotchi::WorkerLink::None.new)
      status, _headers, body = app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(201)
      expect(JSON.parse(body.first)["bridge_port"]).to be_nil
    end
  end

  describe "POST /api/sessions with model" do
    it "starts the session on the given model, and on the default without one or with a blank one" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)
      app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi","model":" box:gemma4-26b "}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi","model_name":"Qwen3-14B"}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi","model":"  "}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi"}'))

      expect(manager.spawn_calls.map { |c| c[:extra] }).to eq([
        { client_id: Samagotchi::ClientId::WEB_CREATE, model_name: "box:gemma4-26b" },
        { client_id: Samagotchi::ClientId::WEB_CREATE, model_name: "Qwen3-14B" },
        { client_id: Samagotchi::ClientId::WEB_CREATE },
        { client_id: Samagotchi::ClientId::WEB_CREATE }
      ])
    end
  end

  describe "POST /api/sessions with llm_context" do
    def create(manager, llm_context)
      body = JSON.generate({ "idle" => true, "llm_context" => llm_context })
      status, _headers, resp = build_app(manager: manager).call(env_for("/api/sessions", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    it "starts the session with its own strategy, apply rule and budget, as /llm-context words them" do
      manager = FakeResponsesManager.new
      expect(create(manager, { "strategy" => "stale,forget", "apply" => "turn_end", "budget" => "64k" }).first).to eq(201)
      expect(create(manager, { "strategy" => "none", "budget" => "off" }).first).to eq(201)
      expect(create(manager, { "budget" => "200k", "cut" => "budget" }).first).to eq(201)

      expect(manager.spawn_calls.map { |c| c[:extra][:setup].llm_context }).to eq(
        [Samagotchi::LLMContextOverride.new(strategy: %i[stale forget], apply: :turn_end, budget_tokens: 64_000),
         Samagotchi::LLMContextOverride.new(strategy: [], budget_tokens: 0),
         Samagotchi::LLMContextOverride.new(budget_tokens: 200_000, cut: :budget)]
      )
    end

    it "passes none when it is absent or every word is default" do
      manager = FakeResponsesManager.new
      build_app(manager: manager).call(env_for("/api/sessions", method: "POST", body: '{"idle":true}'))
      create(manager, { "strategy" => "default", "apply" => "Default" })
      create(manager, {})

      expect(manager.spawn_calls.map { |c| c[:extra] }).to eq([
        { client_id: Samagotchi::ClientId::WEB_CREATE },
        { client_id: Samagotchi::ClientId::WEB_CREATE },
        { client_id: Samagotchi::ClientId::WEB_CREATE }
      ])
    end

    it "answers 400 invalid_llm_context for a bad word, an unknown key or a value that isn't a word, and spawns nothing" do
      manager = FakeResponsesManager.new
      [{ "strategy" => "sideways" }, { "budget" => "12" }, { "cut" => "on" }, { "budget_tokens" => "64000" }, { "strategy" => %w[stale] },
       { "budget" => 64_000 }, "stale", ["stale"]].each do |bad|
        status, payload = create(manager, bad)
        expect([status, payload["error"]]).to eq([400, "invalid_llm_context"]), bad.inspect
      end
      expect(create(manager, { "strategy" => "sideways" }).last["detail"]).to include("unknown llm_context strategy sideways")
      expect(manager.spawn_calls).to be_empty
    end
  end

  describe "POST /api/sessions with thinking" do
    def create(manager, thinking)
      body = JSON.generate({ "idle" => true, "thinking" => thinking })
      status, _headers, resp = build_app(manager: manager).call(env_for("/api/sessions", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    it "starts the session with its own level, none for default" do
      manager = FakeResponsesManager.new
      expect(create(manager, "low").first).to eq(201)
      expect(create(manager, " High ").first).to eq(201)
      expect(create(manager, "default").first).to eq(201)

      expect(manager.spawn_calls.map { |c| c[:extra][:setup] })
        .to eq([Samagotchi::SessionSetup.new(thinking: :low), Samagotchi::SessionSetup.new(thinking: :high), nil])
    end

    it "answers 400 invalid_thinking for a word that isn't a level, and spawns nothing" do
      manager = FakeResponsesManager.new
      ["turbo", "", 3, ["low"], { "level" => "low" }].each do |bad|
        expect(create(manager, bad)).to eq([400, { "error" => "invalid_thinking",
                                                   "detail" => "thinking is one of off, minimal, low, medium, high, xhigh, max, default" }]), bad.inspect
      end
      expect(manager.spawn_calls).to be_empty
    end
  end

  describe "POST /api/sessions with settings" do
    def create(manager, settings, **extra)
      body = JSON.generate({ "idle" => true, "settings" => settings, **extra })
      status, _headers, resp = build_app(manager: manager).call(env_for("/api/sessions", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    def setup_of(core: {}, bundles: {})
      Samagotchi::SessionSetup.new(settings: Samagotchi::SessionConfig::Settings.new(core: core, bundles: bundles))
    end

    before do
      allow(Samagotchi::SessionConfig).to receive(:availability).and_return(Samagotchi::SessionConfig::Availability.new(offered: { "cost-cap" => ["cap"] }, notes: {}))
    end

    it "starts the session with them, flat as chi --set names them (core keys too), none for null" do
      manager = FakeResponsesManager.new
      expect(create(manager, { "cost-cap.cap" => 2.5 }).first).to eq(201)
      expect(create(manager, nil).first).to eq(201)
      expect(create(manager, { "cost-cap.cap" => "0.5", "recap.enabled" => false }).first).to eq(201)
      expect(create(manager, {}).first).to eq(201)

      expect(manager.spawn_calls.map { |c| c[:extra][:setup] })
        .to eq([setup_of(bundles: { "cost-cap" => { "cap" => 2.5 } }), nil,
                setup_of(core: { "recap.enabled" => false }, bundles: { "cost-cap" => { "cap" => 0.5 } }), nil])
    end

    it "answers 400 invalid_settings for another shape, a key no session sets, a bundle or key it doesn't offer, and beside continues" do
      manager = FakeResponsesManager.new
      expect(create(manager, [1])).to eq([400, { "error" => "invalid_settings",
                                                 "detail" => "settings is an object of KEY or BUNDLE.KEY => scalar" }])
      expect(create(manager, { "cost-cap.default" => 1 }))
        .to eq([400, { "error" => "invalid_settings", "detail" => "settings cost-cap.default: cost-cap takes cap" }])
      expect(create(manager, { "guardrails.mode" => "strict" }).last["detail"])
        .to start_with("settings guardrails.mode: guardrails.mode is not a session setting")
      expect(create(manager, { "nope.x" => 1 }).last["detail"]).to include("no installed bundle nope")
      expect(create(manager, { "cost-cap.cap" => 1 }, continues: "abcd").last["detail"])
        .to include("leave out settings")
      expect(manager.spawn_calls).to be_empty
    end
  end

  describe "POST /api/sessions idle with a preview" do
    it "names the idle session by the first message it is about to get; a prompted session takes none" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)
      app.call(env_for("/api/sessions", method: "POST", body: '{"idle":true,"preview":" Say pong "}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"idle":true,"preview":"  "}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"idle":true,"preview":" /callback http://x?code=1"}'))
      app.call(env_for("/api/sessions", method: "POST", body: '{"prompt":"hi","preview":"other"}'))

      expect(manager.spawn_calls.map { |c| [c[:prompt], c[:extra]] }).to eq([
        [nil, { client_id: Samagotchi::ClientId::WEB_CREATE, preview: "Say pong" }],
        [nil, { client_id: Samagotchi::ClientId::WEB_CREATE }],
        [nil, { client_id: Samagotchi::ClientId::WEB_CREATE }], # /callback's code stays out of the lists
        ["hi", { client_id: Samagotchi::ClientId::WEB_CREATE }]
      ])
    end
  end

  # A registry as GET /api/models reads it: list_all_models(force:) answers
  # per host {models:, error:}; default_entry names the default host.
  class FakeModelRegistry
    attr_reader :calls, :entries

    def initialize(results, default_host: "default", delay: 0, cached: nil, entries: {})
      @results = results
      @entries = entries
      @default_host = default_host
      @delay = delay
      @cached = cached
      @calls = []
    end

    def list_all_models(force: true)
      @calls << force
      sleep @delay if @delay.positive? # sleep-ok: a slow listing is the behaviour
      raise @results if @results.is_a?(Exception)

      @results
    end

    def default_entry = Struct.new(:name).new(@default_host)
    def cached_results = @cached
    # A served ref (main:served, a bare one: the default host's), as HostRegistry#served? / #served_entry.
    def served?(raw) = Samagotchi::ServedRef.word?(raw.to_s.split(":").last)
    def served_entry(raw) = Struct.new(:name).new(raw.to_s.include?(":") ? raw.to_s.split(":").first : @default_host)
    # What an EffectiveModel reads its layers with.
    def env = ENV
  end

  def model_info(id) = Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {})

  describe "GET /api/models" do
    it "follows a hosts: edit made while chi web runs, and keeps the registry while hosts: stay" do
      a = { "box" => { name: "box", host: "a", port: 1 } }
      b = a.merge("new" => { name: "new", host: "b", port: 2 })
      hosts = a
      allow(Samagotchi::HostConfig).to receive(:all) { hosts }
      built = []
      allow(Samagotchi::HostRegistry).to receive(:new) do |hosts_config:, **|
        built << hosts_config.keys
        FakeModelRegistry.new(hosts_config.keys.to_h { |k| [k, Samagotchi::HostRegistry::HostListing.new(models: [model_info("m-#{k}")])] },
                              default_host: "box")
      end
      app = described_class.new(manager: FakeResponsesManager.new, session_class: StubSessionLoader)
      names = -> { JSON.parse(app.call(env_for("/api/models"))[2].first)["models"].map { |m| m["name"] } }

      expect(names.call).to include("m-box")
      expect(names.call).not_to include("new:m-new")
      hosts = b
      expect(names.call).to include("m-box", "new:m-new")
      expect(built).to eq([%w[box], %w[box new]])
    end

    def models_payload(registry, **opts)
      app = described_class.new(manager: FakeResponsesManager.new, session_class: StubSessionLoader, registry: registry, **opts)
      yield app if block_given?
      status, _headers, body = app.call(env_for("/api/models"))
      expect(status).to eq(200)
      JSON.parse(body.first)
    end

    it "lists the default host's models bare and the other hosts' as host:model, the default host first, from the cached lists" do
      registry = FakeModelRegistry.new({
        "box" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("gemma4-26b"), model_info("qwen3.6")]),
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it"), model_info("Qwen3-14B")])
      })

      payload = models_payload(registry)

      expect(payload["default"]).to eq("Gemma-4B-it")
      expect(payload["models"].map { |m| m["name"] }).to eq(%w[Gemma-4B-it Qwen3-14B box:gemma4-26b box:qwen3.6])
      expect(payload["models"].last).to eq("name" => "box:qwen3.6", "host" => "box", "id" => "qwen3.6")
      expect(payload).not_to have_key("warning")
      expect(registry.calls).to eq([false])
    end

    it "marks an id the host declares under hosts.<name>.models configured, listed first" do
      declared = Samagotchi::HostModel.parse_map(%w[rr/x], "box")
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]),
                                         "box" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("qwen3.6")]) },
                                       entries: { "box" => Samagotchi::HostRegistry::HostEntry.new(name: "box", models: declared) })

      expect(models_payload(registry)["models"].reject { |m| m["served"] }.drop(1))
        .to eq([{ "name" => "box:rr/x", "host" => "box", "id" => "rr/x", "configured" => true },
                { "name" => "box:qwen3.6", "host" => "box", "id" => "qwen3.6" }])
    end

    it "adds each model's configured sampling, as /model words it, to the models that have some" do
      registry = FakeModelRegistry.new({
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]),
        "work" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("qwen")])
      })
      entries = { "default" => Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1),
                  "work" => Samagotchi::HostRegistry::HostEntry.new(name: "work", host: "h", port: 2, sampling: { temperature: 0.6 }) }
      registry.define_singleton_method(:resolve) do |name|
        host, bare = name.include?(":") ? name.split(":", 2) : ["default", name]
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entries.fetch(host), bare_model: bare, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({})

      payload = models_payload(registry)

      expect(payload["models"].reject { |m| m["served"] }.map { |m| m.except("llm_context", "thinking") }).to eq(
        [{ "name" => "Gemma-4B-it", "host" => "default", "id" => "Gemma-4B-it" },
         { "name" => "work:qwen", "host" => "work", "id" => "qwen", "sampling" => "temperature=0.6 (hosts.work)" }]
      )
    end

    it "adds each model's LLM context, with where each value comes from: a model's llm_context_strategy is its own" do
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it"), model_info("qwen")]) })
      entry = Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1)
      registry.define_singleton_method(:resolve) do |name|
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: name, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({ "qwen" => Samagotchi::ModelSettings.new(llm_context_strategy: %i[stale]) })

      models = models_payload(registry)["models"].to_h { |m| [m["name"], m["llm_context"]] }

      expect(models["qwen"]).to include("strategy" => "stale", "strategy_source" => "model_setting",
                                        "strategy_where" => "models: qwen", "own" => nil)
      expect(models["Gemma-4B-it"]).to include("strategy_source" => "config", "apply" => a_kind_of(String),
                                               "budget_where" => a_kind_of(String))
      expect(models["Gemma-4B-it"]["strategy"]).not_to eq("stale")
    end

    it "adds each model's thinking level with where it comes from, no session's own" do
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it"), model_info("qwen")]) })
      entry = Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1)
      registry.define_singleton_method(:resolve) do |name|
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: name, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({ "qwen" => Samagotchi::ModelSettings.new(thinking: :off) })

      models = models_payload(registry)["models"].to_h { |m| [m["name"], m["thinking"]] }

      expect(models).to eq("qwen" => { "level" => "off", "source" => "models: qwen", "own" => nil },
                           "Gemma-4B-it" => { "level" => "default", "source" => nil, "own" => nil })
    end

    it "lists unique thinking-level entries and reuses the worker's entry for the same model" do
      info = Samagotchi::LLM::ModelInfo.new(
        id: "GPT-X", context_window: nil, supports_tools: nil,
        raw: { "reasoning" => { "supported_efforts" => %w[max low], "default_effort" => "high" } }
      )
      other = Samagotchi::LLM::ModelInfo.new(
        id: "gpt-x", context_window: nil, supports_tools: nil, raw: { "reasoning" => { "efforts" => ["medium"] } }
      )
      entry = Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1, api: :openai)
      registry = FakeModelRegistry.new(
        { "default" => Samagotchi::HostRegistry::HostListing.new(models: [info, other]) },
        entries: { "default" => entry }
      )
      registry.define_singleton_method(:resolve) do |name|
        bare = name == "default:served" ? "GPT-X" : name
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: bare, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      adapter_class = Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(300)
        def list_models = raise("unexpected model-list GET")
      end
      adapter = adapter_class.new
      adapter.store_models!([info, other])
      allow(adapter).to receive(:list_models).and_raise("unexpected model-list GET")
      registry.define_singleton_method(:adapter_for) { |_| adapter }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({})

      worker_levels = Samagotchi::EffectiveModel.of(registry, Samagotchi::ModelChoice.new(name: "GPT-X", typed: "GPT-X"))
        .tap { |effective| adapter.settle_efforts(effective.bare, server: false) }
        .thinking_explained(own: nil).model_levels
      payload = models_payload(registry)
      row = payload["models"].find { |model| model["id"] == "GPT-X" }

      expect(payload["thinking_levels"][row.dig("thinking", "levels_at")]).to eq(worker_levels.transform_keys(&:to_s))
      expect(adapter).not_to have_received(:list_models)
    end

    it "does not attach effort levels when the host listing failed or is unavailable" do
      info = Samagotchi::LLM::ModelInfo.new(id: "m", context_window: nil, supports_tools: nil, raw: {})
      failed = FakeModelRegistry.new({
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [info], error: "down")
      })
      unavailable = FakeModelRegistry.new(nil)

      expect(models_payload(failed)["thinking_levels"]).to eq([])
      expect(models_payload(unavailable)["thinking_levels"]).to eq([])
    end

    it "attaches the resolved host's levels to the explicit default row without a host" do
      info = Samagotchi::LLM::ModelInfo.new(id: "ds", context_window: nil, supports_tools: nil,
                                            raw: { "reasoning" => { "efforts" => %w[low max] } })
      entry = Samagotchi::HostRegistry::HostEntry.new(name: "one", host: "h", port: 1, api: :openai)
      registry = FakeModelRegistry.new({ "one" => Samagotchi::HostRegistry::HostListing.new(models: [info]) },
                                       default_host: "one", entries: { "one" => entry })
      registry.define_singleton_method(:resolve) do |name|
        bare = name.delete_prefix("one:")
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: bare, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("one:ds")
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({})

      payload = models_payload(registry)
      row = payload["models"].find { |model| model["name"] == "one:ds" }

      expect(row["host"]).to be_nil
      expect(payload["thinking_levels"][row.dig("thinking", "levels_at")]["levels"]).to eq(%w[off low max])
    end

    it "lists aliases with their ref, host status and configured thinking or sampling" do
      alias_map = { "fast" => "work:qwen", "maxed" => "work:qwen", "nested" => "work:qwen",
                    "messages-fast" => "messages:qwen", "plain" => "work:qwen" }
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return(alias_map)
      entries = {
        "default" => Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1),
        "work" => Samagotchi::HostRegistry::HostEntry.new(name: "work", host: "h", port: 2),
        "messages" => Samagotchi::HostRegistry::HostEntry.new(name: "messages", host: "h", port: 3, api: :anthropic)
      }
      registry = FakeModelRegistry.new({
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]),
        "work" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("qwen")]),
        "messages" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("qwen")])
      }, entries: entries)
      registry.define_singleton_method(:model_ref) do |name|
        Samagotchi::ModelRef.parse(name, hosts: entries, aliases: alias_map)
      end
      registry.define_singleton_method(:resolve) do |name|
        ref = model_ref(name)
        entry = entries.fetch(ref.host_name || "default")
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: ref.id, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, resolved:, target:| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({
        "fast" => Samagotchi::ModelSettings.new(thinking: :high),
        "maxed" => Samagotchi::ModelSettings.new(sampling: { reasoning_effort: "max" }),
        "nested" => Samagotchi::ModelSettings.new(sampling: { reasoning: { effort: "high" } }),
        "messages-fast" => Samagotchi::ModelSettings.new(sampling: { output_config: { effort: "medium" } })
      })

      aliases = models_payload(registry)["aliases"].to_h { |row| [row["name"], row] }

      expect(aliases["fast"]).to include("ref" => "work:qwen", "host" => "work",
                                         "thinking" => { "level" => "high", "source" => "models: fast", "own" => nil })
      expect(aliases["maxed"]).to include("ref" => "work:qwen", "host" => "work")
      expect(aliases["maxed"]["sampling"]).to include('reasoning_effort="max"')
      expect(aliases["fast"]["effort"]).to eq("high")
      expect(aliases["maxed"]["effort"]).to eq("max")
      expect(aliases["nested"]["effort"]).to eq("high")
      expect(aliases["messages-fast"]["effort"]).to eq("medium")
      expect(aliases["plain"]).not_to have_key("effort")
    end

    it "leaves a model whose LLM context can't be read without one, and the later models' sampling as it is" do
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it"), model_info("qwen")]) })
      entry = Samagotchi::HostRegistry::HostEntry.new(name: "default", host: "h", port: 1, sampling: { temperature: 0.6 })
      registry.define_singleton_method(:resolve) do |name|
        Samagotchi::HostRegistry::ModelTarget.new(model: name, entry: entry, bare_model: name, client: nil)
      end
      registry.define_singleton_method(:lookup_names) { |typed, target:, **| [typed, target.bare_model].uniq }
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({})
      allow(Samagotchi::LLMContextStrategy).to receive(:explain).and_call_original
      allow(Samagotchi::LLMContextStrategy).to receive(:explain).with(having_attributes(target: having_attributes(model: "Gemma-4B-it")), any_args)
                                                                 .and_raise(RuntimeError, "boom")

      models = models_payload(registry)["models"]

      expect(models.map { |m| [m["name"], m.key?("llm_context"), m["sampling"]] }).to eq(
        [["Gemma-4B-it", false, "temperature=0.6 (hosts.default)"], ["qwen", true, "temperature=0.6 (hosts.default)"]]
      )
    end

    it "keeps the default in the list when no host lists it, and leaves :batch variants out" do
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("other"), model_info("other:batch")]) })

      payload = models_payload(registry)

      expect(payload["models"].map { |m| m["name"] }).to eq(%w[Gemma-4B-it other])
      expect(payload["models"].first).to eq("name" => "Gemma-4B-it", "host" => nil, "id" => "Gemma-4B-it")
    end

    it "answers with the other hosts and a warning when a host is down" do
      registry = FakeModelRegistry.new({
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]),
        "cloud" => Samagotchi::HostRegistry::HostListing.new(models: [], error: "connection refused")
      })

      payload = models_payload(registry)

      # The default host lists one id: its served row first; the down host has none.
      expect(payload["models"].map { |m| m["name"] }).to eq(%w[default:served Gemma-4B-it])
      expect(payload["warning"]).to eq("cloud: connection refused")
    end

    it "offers host:served for a host listing one id, with that id; a served default is that row, named so" do
      registry = FakeModelRegistry.new({
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("q8")]),
        "lab" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("a"), model_info("b")])
      })
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("served")
      allow(Samagotchi::ModelSettings).to receive(:all).and_return({})

      payload = models_payload(registry)

      expect(payload["default"]).to eq("default:served")
      expect(payload["default_host"]).to eq("default")
      expect(payload["models"].map { |m| m.slice("name", "host", "id", "served") }).to eq([
        { "name" => "default:served", "host" => "default", "id" => "q8", "served" => true },
        { "name" => "q8", "host" => "default", "id" => "q8" }, { "name" => "lab:a", "host" => "lab", "id" => "a" },
        { "name" => "lab:b", "host" => "lab", "id" => "b" }
      ])
    end

    it "keeps a down host's declared ids, unavailable, next to its warning" do
      declared = Samagotchi::HostModel.parse_map(%w[rr/x], "cloud")
      registry = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]),
                                         "cloud" => Samagotchi::HostRegistry::HostListing.new(models: [], error: "connection refused") },
                                       entries: { "cloud" => Samagotchi::HostRegistry::HostEntry.new(name: "cloud", models: declared) })

      payload = models_payload(registry)

      expect(payload["models"].drop(2))
        .to eq([{ "name" => "cloud:rr/x", "host" => "cloud", "id" => "rr/x", "configured" => true, "unavailable" => true }])
      expect(payload["warning"]).to eq("cloud: connection refused")
    end

    it "answers the default alone with a warning when the registry fails" do
      payload = models_payload(FakeModelRegistry.new(RuntimeError.new("no config")))

      expect(payload.except("toolkits")).to eq("default" => "Gemma-4B-it", "warning" => "no config", "default_host" => "default",
                                               "aliases" => [], "thinking_levels" => [],
                                               "models" => [{ "name" => "Gemma-4B-it", "host" => nil, "id" => "Gemma-4B-it" }])
    end

    it "does not wait past its deadline: a slow listing answers the last cached lists, or the default alone" do
      apps = []
      begin
        slow = FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("late")]) }, delay: 3)
        started = mono
        payload = models_payload(slow, models_wait_timeout: 0.05) { |app| apps << app }

        expect(mono - started).to be < time_bound(1.5, below: 3) # not the full 3 s listing
        expect(payload["models"].map { |m| m["name"] }).to eq(%w[Gemma-4B-it])
        expect(payload["warning"]).to eq("the hosts are still listing their models")

        cached = FakeModelRegistry.new(
          { "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("late")]) }, delay: 1,
          cached: { "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it"), model_info("old")]) }
        )
        payload = models_payload(cached, models_wait_timeout: 0.05) { |app| apps << app }
        expect(payload["models"].map { |m| m["name"] }).to eq(%w[Gemma-4B-it old])
      ensure
        apps.each do |app|
          thread = app.instance_variable_get(:@models_thread)
          thread&.kill
          thread&.join
        end
      end
    end

    describe "toolkits (the start page's picker)" do
      let(:registry) { FakeModelRegistry.new({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [model_info("Gemma-4B-it")]) }) }

      def stub_toolkit_config(kits: nil, default: nil, suggest: nil, system_one_host: nil)
        allow(Samagotchi::Toolkit).to receive(:config_kits).and_return(kits)
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("toolkit.default").and_return(default)
        allow(Samagotchi::Config).to receive(:get).with("toolkit.suggest.mode").and_return(suggest)
        allow(Samagotchi::Config).to receive(:get).with("system_one.host").and_return(system_one_host)
      end

      it "lists the built-ins and config kits a new session can start on, with their descriptions" do
        stub_toolkit_config(kits: {
          "web" => { "base" => "lean", "add" => ["web_search"], "description" => "browsing the web" },
          "plain" => { "base" => "lean" },
          "undecided" => { "base" => "lean" },
          "on_bundle" => { "base" => "bundle_kit" },
          "broken" => { "base" => "lean", "groups" => 3 }
        })

        toolkits = models_payload(registry)["toolkits"]

        expect(toolkits).to eq("default" => "lean", "suggest" => "off",
                               "kits" => [{ "name" => "full" }, { "name" => "lean" },
                                          { "name" => "web", "description" => "browsing the web" }, { "name" => "plain" }])
      end

      it "always lists the configured default, first when chi web can't resolve it (a bundle kit)" do
        stub_toolkit_config(default: "bundle_kit")

        toolkits = models_payload(registry)["toolkits"]

        expect(toolkits["default"]).to eq("bundle_kit")
        expect(toolkits["kits"].map { |k| k["name"] }).to eq(%w[bundle_kit full lean])
      end

      it "says suggest on only with on mode, a System 1 host and two described candidates" do
        described = { "web" => { "base" => "lean", "description" => "the web" },
                      "docs" => { "base" => "lean", "description" => "writing docs" } }
        cases = [
          [{ kits: described, suggest: "on", system_one_host: "s1" }, "on"],
          [{ kits: described, suggest: "on" }, "off"],
          [{ kits: described.slice("web"), suggest: "on", system_one_host: "s1" }, "off"],
          [{ kits: described, suggest: "audit", system_one_host: "s1" }, "audit"],
          [{ kits: described }, "off"]
        ]

        cases.each do |config, expected|
          stub_toolkit_config(**config)
          expect(models_payload(registry)["toolkits"]["suggest"]).to eq(expected), config.inspect
        end
      end

      it "leaves toolkits out when they can't be read, never a 500" do
        stub_toolkit_config
        allow(Samagotchi::Toolkit).to receive(:kits).and_raise(RuntimeError, "boom")

        payload = models_payload(registry)

        expect(payload).not_to have_key("toolkits")
        expect(payload["models"].map { |m| m["name"] }).to eq(%w[default:served Gemma-4B-it])
      end
    end
  end

  describe "GET /" do
    it "serves index.html with hard no-cache headers and no polling code" do
      app = build_app(manager: FakeResponsesManager.new)
      status, headers, body = app.call(env_for("/"))

      expect(status).to eq(200)
      expect(headers["Cache-Control"]).to eq("no-store, no-cache, must-revalidate, max-age=0")
      expect(headers["Pragma"]).to eq("no-cache")
      expect(headers["Expires"]).to eq("0")
      expect(body.first).not_to include("startPoll")
      expect(body.first).to include("/assets/app.js")
    end

    # Without an icon Safari draws a "1" monogram from 127.0.0.1.
    it "links the SVG favicon, served as image/svg+xml" do
      app = build_app(manager: FakeResponsesManager.new)
      expect(app.call(env_for("/"))[2].first).to include('<link rel="icon" href="/assets/favicon.svg" type="image/svg+xml">')

      status, headers, body = app.call(env_for("/assets/favicon.svg"))
      expect([status, headers["Content-Type"]]).to eq([200, "image/svg+xml"])
      expect(body.first).to start_with("<svg")
    end

    # Assets revalidate on every load (no max-age), so a gem upgrade + chi web
    # restart reaches the browser at once, ES-module imports included; the
    # ETag keeps an unchanged asset a bodyless 304.
    it "serves assets with no-cache and a content ETag, 304 when it still matches" do
      app = build_app
      %w[/assets/app.js /assets/turn_block.js].each do |path|
        status, headers, body = app.call(env_for(path))
        expect(status).to eq(200)
        expect(headers["Cache-Control"]).to eq("no-cache")
        etag = headers["ETag"]
        expect(etag).to match(%r{\AW/"[0-9a-f]{32}"\z})
        expect(body.first.bytesize).to eq(headers["Content-Length"].to_i)

        status, headers, body = app.call(env_for(path, headers: { "HTTP_IF_NONE_MATCH" => etag }))
        expect([status, headers["ETag"], headers["Cache-Control"], body]).to eq([304, etag, "no-cache", []])
        expect(app.call(env_for(path, headers: { "HTTP_IF_NONE_MATCH" => %(#{etag.delete_prefix("W/")}, "x") }))[0]).to eq(304)
        expect(app.call(env_for(path, headers: { "HTTP_IF_NONE_MATCH" => '"stale"' }))[0]).to eq(200)
      end
      expect(app.call(env_for("/assets/app.js"))[1]["ETag"]).not_to eq(app.call(env_for("/assets/turn_block.js"))[1]["ETag"])
    end

    it "tells the page the chi version it was served by" do
      _status, _headers, body = build_app.call(env_for("/"))

      expect(body.first).to include(%(data-version="#{Samagotchi::VERSION}"))
    end

    it "tells the page where the sessions are stored, ~ for the home folder" do
      status, _headers, body = build_app(state_dir: File.join(Dir.home, "st<a>", "sessions")).call(env_for("/"))

      expect(status).to eq(200)
      expect(body.first).to include('<body data-sessions-dir="~/st&lt;a&gt;/sessions" ')
      expect(body.first).not_to include(".local/state")
    end

    # The stage is the page's only view: no data-view on its body, and an old
    # ?view=turn link opens the same page.
    it "tells the page no view: the stage is the only one, ?view= is ignored" do
      app = build_app
      page = ->(path) { app.call(env_for(path))[2].first }

      expect(page.call("/")).not_to include("data-view=")
      expect(page.call("/?view=turn")).not_to include("data-view=")
      expect(page.call("/?view=turn")).to eq(page.call("/"))
    end

    # web.working_set (on by default) turns the stage's working set on;
    # ?working_set=1|0 overrides it for one page load, anything else is
    # ignored. Off, the page carries no attribute at all.
    it "tells the page the working set is on: by default, from the config, or ?working_set=1|0 for one page load" do
      page = ->(path, **opts) { build_app(**opts).call(env_for(path))[2].first }

      expect(page.call("/")).to include(' data-working-set="1"')
      expect(page.call("/", working_set: false)).not_to include("data-working-set")
      expect(page.call("/?working_set=1", working_set: false)).to include(' data-working-set="1"')
      expect(page.call("/?working_set=0")).not_to include("data-working-set")
      expect(page.call("/?working_set=yes", working_set: false)).not_to include("data-working-set")
      expect(page.call("/?working_set=yes")).to include(' data-working-set="1"')
    end

    # web.reload_check (off by default): the page's reload check
    # (reload_check.js) runs only when the body says so.
    it "tells the page the reload check is on only when it is" do
      page = ->(**opts) { build_app(**opts).call(env_for("/"))[2].first }

      expect(page.call).not_to include("data-reload-check")
      expect(page.call(reload_check: true)).to include(' data-reload-check="1"')
    end

    # web.stage_collapsed (off by default): every session's stage starts
    # folded (session_prefs.js reads the attribute's presence).
    it "tells the owner's page the stage's fold default only when it is on" do
      page = ->(**opts) { build_app(**opts).call(env_for("/"))[2].first }

      expect(page.call).not_to include("data-stage-collapsed")
      expect(page.call(stage_collapsed: true)).to include(' data-stage-collapsed="1"')
    end

    it "names the commands whose lines the page keeps out of its own ↑, as the prompt history does" do
      names = build_app.call(env_for("/"))[2].first[/ data-private-commands="([^"]*)"/, 1].split

      expect(names).to include("/callback", "/edits", "/share")
      registry = Samagotchi::SessionCommandCatalog.builtin_registry
      left_out = ["/callback http://127.0.0.1/?code=1", "/edits apply {}", "/share", "/participants", "/model x", "/title x", "/recap off"]
      expect(left_out.select { |line| registry.private_args?(line) }.map { |line| line.split.first }).to match_array(names)
    end

    describe "the commands its start page knows (start_commands.js)" do
      let(:tmpdir) { Dir.mktmpdir("start-commands") }

      around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }
      after { FileUtils.rm_rf(tmpdir) }

      def install(name, commands, plugin: "", **manifest)
        dir = File.join(tmpdir, "src-#{name}")
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "plugin.rb"), plugin)
        File.write(File.join(dir, "manifest.yml"), YAML.dump(
          { "name" => name, "version" => "1.0.0", "scope" => "system", "files" => {}, "start_commands" => commands,
            "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(plugin)}" } }.merge(manifest)
        ))
        Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, force: true, chi_version: "999.0.0").run
      end

      def page = build_app.call(env_for("/"))[2].first
      def offered(body = page) = JSON.parse(CGI.unescapeHTML(body[/ data-start-commands="([^"]*)"/, 1]))

      it "names chi's own, and offers the few good as a first line, a new session's bundles' too, escaped" do
        core = page[/ data-core-commands="([^"]*)"/, 1].split
        expect(core).to include("/help", "/model", "/objectives", "/exit")
        expect(core).not_to include("!", "!rollback", "/share")
        expect(offered.map { |row| row.values_at("name", "source") }).to eq([%w[/objectives core], %w[/title core]])

        install("caps", { "/cap" => %(cap <b>"it"</b>: /cap 5), "/model" => "chi's own name", "/title" => "x" })
        install("future", { "/later" => "x" }, "requires_chi" => ">= 999.0.0")
        body = page
        expect(offered(body)).to include("name" => "/cap", "description" => %(cap <b>"it"</b>: /cap 5), "source" => "caps")
        expect(offered(body).map { |row| row["name"] }).to eq(%w[/objectives /title /cap])
        expect(body).not_to include("cap <b>")
      end

      it "offers /bundle, and not the bundle's own, for one that new sessions start without" do
        install("caps", { "/cap" => "cap it: /cap 5" })
        File.write(File.join(tmpdir, "config", "samagotchi", "config.yml"), YAML.dump("bundle" => { "on_demand" => ["caps"] }))
        expect(offered.map { |row| row["name"] }).to eq(%w[/objectives /title /bundle])
        expect(offered.last["description"]).to end_with(": /bundle caps")
      end

      it "still serves the page with core's when the bundles don't read" do
        allow(Samagotchi::InstalledBundles).to receive(:standings).and_raise(Errno::EACCES)
        allow(Samagotchi::Log).to receive(:warn)
        expect(offered.map { |row| row["name"] }).to eq(%w[/objectives /title])
      end
    end

    it "marks only commands of core that stand alone as names, each with an example" do
      catalog = Samagotchi::SessionCommandCatalog
      catalog.start_commands(["btw"]).each do |name, words|
        expect(catalog.builtin_name(name)).to eq(name)
        expect(words).to include(": #{name} ")
      end
    end

    # The page parses them (annotate_presets.js); an empty one is kept so
    # it means "none", not the default.
    it "hands the page the annotate presets, escaped, empty kept, a list joined" do
      page = ->(**opts) { build_app(**opts).call(env_for("/"))[2].first }

      expect(page.call).to include(' data-annotate-presets="Agreed|Could you please elaborate?"')
      expect(page.call(annotate_presets: %(Say "hi" & <b>|No))).to include(' data-annotate-presets="Say &quot;hi&quot; &amp; &lt;b&gt;|No"')
      expect(page.call(annotate_presets: "")).to include(' data-annotate-presets=""')
      expect(page.call(annotate_presets: %w[Agreed Why?])).to include(' data-annotate-presets="Agreed|Why?"')
      # Spliced in by a block: \& and \` are text, not backreferences.
      expect(page.call(annotate_presets: %w[A\\&B C\\`D])).to include(' data-annotate-presets="A\\&amp;B|C\\`D"')
    end
  end

  describe "session_to_json" do
    it "includes first_preview in the session payload" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.first_preview = "cached preview"
      session.last_prompt = "original prompt"

      json = app.send(:session_to_json, session)
      expect(json[:first_preview]).to eq("cached preview")
      expect(json[:last_prompt]).to eq("original prompt")
    end

    it "uses first_preview over last_prompt when both present" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd)
      session.first_preview = "first user message"
      session.last_prompt = "last prompt"

      json = app.send(:session_to_json, session)
      expect(json[:first_preview]).to eq("first user message")
    end
  end

  describe "bridge_get_json" do
    it "returns nil when no live bridge sidecar is present" do
      app = build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir)
      expect(app.send(:bridge_get_json, "does-not-exist", "state")).to be_nil
    end
  end

  describe "#inspect" do
    it "never prints the LAN token, but still names the class and the LAN ip" do
      app = build_app(state_dir: Dir.mktmpdir, lan: { ip: "192.168.1.55", token: "lan-SECRET-tok" })
      expect(app.inspect).to start_with("#<Samagotchi::Web::App")
      [app.inspect, app.pretty_inspect, [app].inspect].each do |text|
        expect(text).to include("192.168.1.55")
        expect(text).not_to include("lan-SECRET-tok")
      end
    end
  end

  describe "ProxyStreamBody" do
    it "never prints the request's cookie or Authorization header in #inspect" do
      proxy = described_class::ProxyStreamBody.new(
        client: Samagotchi::BridgeClient.new(session_id: "s1", port: 1, secret: bridge_secret),
        opened: Samagotchi::BridgeClient::StreamOpen::Opened.new(sock: StringIO.new, status: 200, headers: {}),
        query: "?from_seq=0",
        headers: { "HTTP_COOKIE" => "chi_token=cookie-SECRET", "HTTP_AUTHORIZATION" => "Bearer auth-SECRET",
                   "HTTP_LAST_EVENT_ID" => "7" }
      )
      expect(proxy.inspect).to start_with("#<Samagotchi::Web::App::ProxyStreamBody")
      expect(proxy.inspect).to include("?from_seq=0")
      expect(proxy.inspect).not_to include("cookie-SECRET")
      expect(proxy.inspect).not_to include("auth-SECRET")
      expect(proxy.inspect).not_to include(bridge_secret)
    end

    # Capture the raw request a ProxyStreamBody issues against the upstream bridge.
    def capture_bridge_request(headers:, query: "")
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      client = Samagotchi::BridgeClient.new(session_id: "s1", port: port, secret: bridge_secret)
      request = nil
      t = Thread.new do
        conn = server.accept
        request = conn.readpartial(16_384)
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        conn.close
      end
      t.report_on_exception = false
      opened = client.open_stream(query: query, last_event_id: headers["HTTP_LAST_EVENT_ID"])
      proxy = described_class::ProxyStreamBody.new(client: client, opened: opened, query: query, headers: headers)
      proxy.each { |_chunk| nil }
      join!(t, "the fake bridge")
      request
    end

    it "forwards the Last-Event-ID header so the bridge resumes from the browser cursor" do
      raw = capture_bridge_request(headers: { "HTTP_LAST_EVENT_ID" => "7" }, query: "?from_seq=0")
      expect(raw).to include("Last-Event-ID: 7\r\n", "X-Chi-Bridge: #{bridge_secret}\r\n")
      expect(raw).to include("GET /session/s1/stream?from_seq=0 HTTP/1.1")
    end

    # The browser's cursor names its worker; the Bridge, not the proxy,
    # decides whether it replays or resets.
    it "forwards an epoch-bearing Last-Event-ID unchanged" do
      raw = capture_bridge_request(headers: { "HTTP_LAST_EVENT_ID" => "25-1a2b3c4d" }, query: "?from_seq=0")
      expect(raw).to include("Last-Event-ID: 25-1a2b3c4d\r\n")
    end

    it "omits the header when the client sent no Last-Event-ID" do
      raw = capture_bridge_request(headers: {})
      expect(raw).not_to include("Last-Event-ID")
      expect(raw).to include("GET /session/s1/stream HTTP/1.1")
    end

    # rackup's WEBrick joins every request thread before `run` returns, so a
    # proxy blocked on a quiet bridge would hang Ctrl-C of chi web.
    context "with a bridge that sends its headers, one frame, then stays quiet" do
      let(:server) { TCPServer.new("127.0.0.1", 0) }
      let(:upstream) { Queue.new }

      before do
        @accepter = Thread.new do
          conn = server.accept
          conn.readpartial(16_384)
          conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nid: 1\r\ndata: {}\r\n\r\n")
          upstream << conn
          sleep # sleep-ok: holds the quiet stream open
        end
        @accepter.report_on_exception = false
      end

      after do
        @accepter.kill
        server.close
      end

      # running: [running?, times asked]
      def proxy_for(running)
        client = Samagotchi::BridgeClient.new(session_id: "s1", port: server.local_address.ip_port, secret: bridge_secret)
        opened = client.open_stream
        asked = lambda do
          running[1] = running[1].to_i + 1
          running[0]
        end
        described_class::ProxyStreamBody.new(client: client, opened: opened, query: "", headers: {}, server_running: asked)
      end

      it "ends the body within a poll of the server leaving :Running, and closes the bridge socket" do
        running = [true]
        chunks = Queue.new
        reader = Thread.new { proxy_for(running).each { |chunk| chunks << chunk } }
        expect(pop!(chunks, "the first frame")).to eq("id: 1\r\ndata: {}\r\n\r\n")
        conn = pop!(upstream, "the bridge connection")

        running[0] = false
        started = mono

        join!(reader, "the proxy")
        expect(mono - started).to be < time_bound(2.5) # a STREAM_POLL (0.5 s) or so, not a hang
        expect(conn.wait_readable(5)).to be_truthy
        expect(conn.read_nonblock(1, exception: false)).to be_nil # EOF: the proxy closed its end
      ensure
        reader&.kill
      end

      it "keeps a quiet stream open while the server is running, and forwards what comes next unchanged" do
        running = [true]
        chunks = Queue.new
        reader = Thread.new { proxy_for(running).each { |chunk| chunks << chunk } }
        pop!(chunks, "the first frame")
        conn = pop!(upstream, "the bridge connection")

        # Asked twice more: two poll intervals of silence went by.
        asked = running[1].to_i
        wait_for("two silent polls") { running[1] >= asked + 2 }
        expect(reader).to be_alive

        conn.write(": ping\r\n\r\n")
        expect(pop!(chunks, "the ping")).to eq(": ping\r\n\r\n")
        conn.close
        join!(reader, "the proxy") # the bridge's close still ends it
      ensure
        reader&.kill
      end
    end
  end

  describe "session status" do
    let(:state_dir) { Dir.mktmpdir("web-status-spec") }
    let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir) }
    let(:app) { build_app(manager: Samagotchi::SessionManager, state_dir: state_dir, session_class: Samagotchi::Session, hub: hub) }

    after do
      hub.stop
      FileUtils.rm_rf(state_dir)
    end

    def saved_session(status)
      Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.status = status
        s.save(state_dir: state_dir)
      end
    end

    it "shows a 'running' left behind by a dead worker as idle, in the list and the session view" do
      session = saved_session("running")
      stub_snapshot_get(app, session.id, nil)
      allow(app).to receive(:bridge_event_seq).and_return(nil)

      hub.scan
      _, _, list = app.call(env_for("/api/sessions"))
      _, _, show = app.call(env_for("/api/sessions/#{session.id}"))

      expect(JSON.parse(list.first).map { |s| s["status"] }).to eq(["idle"])
      expect(JSON.parse(show.first).dig("session", "status")).to eq("idle")
    end

    it "names each session's owner (worker, tui or none) in the list and the session view" do
      worker, tui, free = %w[idle idle idle].map { |st| saved_session(st) }
      locks = { worker => "worker", tui => "tui" }.map do |session, kind|
        Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), kind: kind)
      end
      allow(app).to receive(:worker_link).and_return(none_link)
      allow(app).to receive(:bridge_event_seq).and_return(nil)

      hub.scan
      _, _, list = app.call(env_for("/api/sessions"))
      owners = JSON.parse(list.first).to_h { |s| [s["id"], s["owner"]] }
      _, _, show = app.call(env_for("/api/sessions/#{tui.id}"))

      expect(owners).to eq(worker.id => "worker", tui.id => "tui", free.id => nil)
      expect(JSON.parse(show.first).dig("session", "owner")).to eq("tui")
    ensure
      locks&.each(&:release)
    end

    it "gives each session in the list its recap's first sentence" do
      with, without = %w[idle idle].map { |st| saved_session(st) }
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(with.id, state_dir: state_dir))
      File.write(File.join(Samagotchi::Session.session_dir(with.id, state_dir: state_dir), "recap.json"),
                 JSON.generate(text: "We fixed the login. Then the tests.", covered: 2))
      allow(app).to receive(:worker_link).and_return(none_link)
      allow(app).to receive(:bridge_event_seq).and_return(nil)

      hub.scan
      _, _, list = app.call(env_for("/api/sessions"))

      expect(JSON.parse(list.first).to_h { |s| [s["id"], s["recap"]] }).to eq(with.id => "We fixed the login.", without.id => nil)
    end

    it "takes the turn state from the live worker when there is one" do
      session = saved_session("running")
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), kind: "worker")
      stub_snapshot_get(app, session.id, { "session_state_snapshot" => { "status" => "idle", "event_seq" => 3 } })

      _, _, show = app.call(env_for("/api/sessions/#{session.id}"))
      hub.scan
      _, _, list = app.call(env_for("/api/sessions"))

      expect(JSON.parse(show.first).dig("session", "status")).to eq("idle")
      # The list trusts disk for a live worker (it saves "running" before each turn).
      expect(JSON.parse(list.first).map { |s| s["status"] }).to eq(["running"])
    ensure
      lock&.release
    end
  end

  describe "POST /api/sessions/:id/turn" do
    it "forwards a valid verify anchor and drops a malformed one" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      verify = { "turn_id" => "123e4567-e89b-12d3-a456-426614174000", "quote" => "the claim" }
      allow(bridge).to receive(:post_turn).with(hash_including(prompt: "check", client_id: Samagotchi::ClientId::WEB_UNNAMED, anchors: anything,
                                                               enqueued_id: kind_of(String))).and_return(
                                                                 Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted"}')
                                                               )

      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                        body: JSON.generate(prompt: "check", verify: verify)))
      expect(status).to eq(202)
      expect(bridge).to have_received(:post_turn).with(hash_including(prompt: "check", client_id: Samagotchi::ClientId::WEB_UNNAMED,
                                                                      anchors: Samagotchi::TurnAnchors.new(verify: verify),
                                                                      enqueued_id: kind_of(String))).once

      allow(bridge).to receive(:post_turn).with(hash_including(prompt: "check", client_id: Samagotchi::ClientId::WEB_UNNAMED,
                                                               enqueued_id: kind_of(String))).and_return(
                                                                 Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted"}')
                                                               )
      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                        body: '{"prompt":"check","verify":{"turn_id":"bad","quote":"x"}}'))
      expect(status).to eq(202)
      expect(bridge).to have_received(:post_turn).with(hash_excluding(:anchors)).once
    end

    it "never takes reply_for from its body: only POST …/ask declares one" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn).and_return(Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted"}'))

      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                        body: JSON.generate(prompt: "hi", reply_for: { formatting: "plain" })))
      expect(status).to eq(202)
      expect(bridge).to have_received(:post_turn).with(hash_excluding(:anchors)).once
    end

    it "forwards a valid Revise draft and drops a malformed one" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn).and_return(Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted"}'))
      revises = { "turn_id" => "123e4567-e89b-12d3-a456-426614174000" }

      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                        body: JSON.generate(prompt: "shorter", revises: revises)))
      expect(status).to eq(202)
      expect(bridge).to have_received(:post_turn).with(hash_including(prompt: "shorter", client_id: Samagotchi::ClientId::WEB_UNNAMED,
                                                                      anchors: Samagotchi::TurnAnchors.new(revises: revises),
                                                                      enqueued_id: kind_of(String)))

      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                        body: '{"prompt":"again","revises":{"turn_id":"v1"}}'))
      expect(status).to eq(202)
      expect(bridge).to have_received(:post_turn).with(hash_including(prompt: "again", client_id: Samagotchi::ClientId::WEB_UNNAMED,
                                                                      enqueued_id: kind_of(String)))
    end

    it "enqueues through the live bridge, forwarding the client id and returning the bridge's enqueued_id" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).with("s1").and_return(bridge)
      allow(bridge).to receive(:post_turn).with(hash_including(prompt: "hi", client_id: "web:tab-1",
                                                               enqueued_id: kind_of(String))).and_return(
                                                                 Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted","enqueued_id":"e-bridge","session_id":"s1"}')
                                                               )
      expect(manager).not_to receive(:write_turn_input)

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST", body: '{"prompt":"hi","client_id":"web:tab-1"}'))

      expect(status).to eq(202)
      expect(JSON.parse(body.first)).to include("status" => "accepted", "enqueued_id" => "e-bridge", "session_id" => "s1")
      expect(manager.resume_calls.map(&:first)).to eq(["s1"])
    end

    it "falls back to the input file when the bridge closes before the post" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn).and_raise(Errno::ECONNREFUSED)
      expect(manager).to receive(:write_turn_input).and_return(true)

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(202)
      expect(JSON.parse(body.first)).to include("status" => "accepted")
    end

    it "answers 504 and queues no file when the bridge times out" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn).and_raise(Errno::ETIMEDOUT)
      expect(manager).not_to receive(:write_turn_input)

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(504)
      expect(JSON.parse(body.first)).to include("error" => "worker_timeout", "arrival" => "unknown",
                                                "detail" => /isn't known whether it arrived; check the session/)

      # The page names its line: sent again, it is the same one.
      named = JSON.generate(prompt: "hi", send_id: "123e4567-e89b-12d3-a456-426614174000")
      _status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST", body: named))
      expect(JSON.parse(body.first)["detail"]).to end_with("sent again unchanged, it won't run twice")
    end

    it "falls back to the input file when no bridge comes up" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      allow(app).to receive(:live_bridge_client).and_return(nil)
      queued = nil
      expect(manager).to receive(:write_turn_input) { |id, **kw| queued = [id, kw]; true }

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST", body: '{"prompt":"hi","client_id":"web:tab-1"}'))

      expect(status).to eq(202)
      ack = JSON.parse(body.first)
      expect(ack).to include("status" => "accepted", "enqueued_id" => kind_of(String))
      expect(queued).to match(["s1", { prompt: "hi", client_id: "web:tab-1", enqueued_id: ack["enqueued_id"], state_dir: anything }])
    end

    it "forwards the body's delivery to the bridge, and writes it into the fallback file" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn)
        .with(hash_including(prompt: "later", client_id: "web:tab-1", delivery: "cut", enqueued_id: kind_of(String)))
        .and_return(Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted"}'))

      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                 body: '{"prompt":"later","client_id":"web:tab-1","delivery":"cut"}'))
      expect(status).to eq(202)

      queued = nil
      expect(manager).to receive(:write_turn_input) { |id, **kw| queued = [id, kw]; true }
      allow(bridge).to receive(:post_turn).and_raise(Errno::ECONNREFUSED)
      status, = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                 body: '{"prompt":"now","client_id":"web:tab-1","delivery":"cut"}'))
      expect(status).to eq(202)
      expect(queued).to match(["s1", hash_including(prompt: "now", delivery: "cut")])
    end

    it "forwards a queue delivery to the bridge" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn)
        .with(hash_including(prompt: "later", client_id: "web:tab-1", delivery: "queue", enqueued_id: kind_of(String)))
        .and_return(Samagotchi::BridgeClient::Response.new(status: 202, body: '{"status":"accepted","delivery":"queue"}'))

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                body: '{"prompt":"later","client_id":"web:tab-1","delivery":"queue"}'))

      expect(status).to eq(202)
      expect(JSON.parse(body.first)).to include("delivery" => "queue")
    end

    # A worker from before P3 answers a queue with 400 delivery_unavailable:
    # the refusal reaches the page, and no input file would steer.
    it "answers an old worker's refusal of a queue with its code and detail, writing no file" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient, features: Samagotchi::Bridge::FEATURES)
      allow(app).to receive(:live_bridge_client).and_return(bridge)
      allow(bridge).to receive(:post_turn).and_return(
        Samagotchi::BridgeClient::Response.new(status: 400, body: '{"error":"delivery_unavailable","detail":"not yet"}')
      )
      expect(manager).not_to receive(:write_turn_input)

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                body: '{"prompt":"later","delivery":"queue"}'))

      expect(status).to eq(400)
      expect(JSON.parse(body.first)).to eq("error" => "delivery_unavailable", "detail" => "not yet")
    end

    it "refuses a delivery that is not a string" do
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: Dir.mktmpdir)
      expect(manager).not_to receive(:write_turn_input)

      status, _headers, body = app.call(env_for("/api/sessions/s1/turn", method: "POST",
                                                body: '{"prompt":"hi","delivery":5}'))

      expect(status).to eq(400)
      expect(JSON.parse(body.first)).to include("error" => "bad_delivery")
    end
  end

  describe "a session another process owns (TUI or worker)" do
    let(:state_dir) { Dir.mktmpdir("web-owner-spec") }
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.save(state_dir: state_dir)
      end
    end
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
    let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir) }
    let(:app) { build_app(manager: Samagotchi::SessionManager, state_dir: state_dir, session_class: Samagotchi::Session, hub: hub) }

    after do
      @lock&.release
      hub.stop
      FileUtils.rm_rf(state_dir)
    end

    def input_files
      Dir.glob(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR, "*"))
    end

    it "answers POST /turn with 409 and queues nothing" do
      @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "tui")
      allow(Process).to receive(:spawn)

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(409)
      expect(JSON.parse(body.first)).to include("error" => "owned_by_tui")
      expect(Process).not_to have_received(:spawn)
      expect(input_files).to be_empty
    end

    it "withdraws a turn written just as a TUI took the session" do
      allow(Samagotchi::SessionManager).to receive(:resume_session) do
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "tui")
        session
      end

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(409)
      expect(JSON.parse(body.first)).to include("error" => "owned_by_tui")
      expect(input_files).to be_empty
    end

    it "wakes a worker when the one it found idle-exits before the write" do
      @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      allow(Process).to receive(:spawn).and_return(50_005)
      # The worker leaves between the resume (which saw it) and the write.
      allow(app).to receive(:live_bridge_client) do
        @lock.release
        nil
      end

      status, _headers, _body = app.call(env_for("/api/sessions/#{session.id}/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(202)
      expect(Process).to have_received(:spawn).once
      expect(input_files.size).to eq(1)
    end

    it "leaves a live worker to read the file" do
      @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
      allow(Process).to receive(:spawn)
      allow(app).to receive(:live_bridge_client).and_return(nil)

      status, _headers, _body = app.call(env_for("/api/sessions/#{session.id}/turn", method: "POST", body: '{"prompt":"hi"}'))

      expect(status).to eq(202)
      expect(Process).not_to have_received(:spawn)
    end

    it "restarts the session's worker on POST /restart and says which chi the new one runs" do
      allow(Samagotchi::SessionManager).to receive(:restart_session)
        .and_return(Samagotchi::SessionManager::Restarted.new(session_id: session.id, from_version: "0.18.1",
                                                              version: "0.19.0"))

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/restart", method: "POST"))

      expect(status).to eq(200)
      expect(JSON.parse(body.first)).to eq("status" => "restarted", "session_id" => session.id,
                                           "from_version" => "0.18.1", "version" => "0.19.0")
      expect(Samagotchi::SessionManager).to have_received(:restart_session)
        .with(session.id, state_dir: state_dir, client_id: "web:restart", start_stopped: true)
    end

    it "answers POST /restart with 409 and the reason in words when it can't" do
      refusals = { question_pending: "held", not_running: "not_running", unsupported: "unsupported" }
      refusals.each do |reason, error|
        allow(Samagotchi::SessionManager).to receive(:restart_session)
          .and_raise(Samagotchi::SessionManager::RestartRefused.new(session.id, reason, version: "0.18.0"))

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/restart", method: "POST"))

        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => error, "reason" => reason.to_s,
                                                  "detail" => Samagotchi::SessionManager::RestartRefused.words(session.id, reason, "0.18.0"))
      end
    end

    it "waits (bounded) for the worker to let go on POST /stop, so a resume after it spawns a fresh one" do
      allow(Samagotchi::SessionManager).to receive(:stop_session).and_return(true)

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST"))

      expect(status).to eq(200)
      expect(JSON.parse(body.first)).to eq("status" => "stopped", "session_id" => session.id, "released" => true)
      expect(Samagotchi::SessionManager).to have_received(:stop_session)
        .with(session.id, state_dir: state_dir, wait: Samagotchi::Web::App::STOP_WAIT_SECONDS)
    end

    it "waits the body's seconds on POST /stop (a CLI through --remote), capped at the CLI's own wait" do
      allow(Samagotchi::SessionManager).to receive(:stop_session).and_return(true)

      [[{ wait: 7 }, 7], [{ wait: 600 }, Samagotchi::SessionManager::STOP_WAIT], [{ wait: "x" }, 2.0], [{ wait: -1 }, 2.0]]
        .each do |body, wait|
          app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST", body: JSON.generate(body)))
          expect(Samagotchi::SessionManager).to have_received(:stop_session).with(session.id, state_dir: state_dir, wait: wait).at_least(:once)
        end
    end

    it "says on POST /stop when the worker had not let go within its wait (released: false)" do
      allow(Samagotchi::SessionManager).to receive(:stop_session).and_return(false)

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST"))

      expect(status).to eq(200)
      expect(JSON.parse(body.first)).to eq("status" => "stopped", "session_id" => session.id, "released" => false)
    end

    it "answers POST /stop with 409 stop_held at once, in the holder's words, while a delete holds the session, nothing marked" do
      FileUtils.mkdir_p(session_dir)
      taken = Queue.new
      release = Queue.new
      holder = Thread.new do
        Samagotchi::SessionTransition.exclusive([session.id], kind: :delete, state_dir: state_dir) do
          taken << true
          release.pop
        end
      end
      taken.pop
      started = SpecWaiting.mono

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST"))

      expect(SpecWaiting.mono - started).to be < time_bound(1, below: Samagotchi::SessionManager::STOP_LOCK_WAIT)
      expect(status).to eq(409)
      expect(JSON.parse(body.first)).to include("error" => "stop_held", "kind" => "delete", "session_id" => session.id,
                                                "message" => "session #{session.id[0, 8]} is being deleted")
      expect(Samagotchi::Session.stopped_marker?(session.id, state_dir: state_dir)).to be(false)
    ensure
      release&.push(true)
      holder&.join
    end

    it "answers POST /stop with 409 and signals nothing" do
      @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "tui")
      allow(Process).to receive(:kill)

      status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/stop", method: "POST"))

      expect(status).to eq(409)
      expect(JSON.parse(body.first)).to include("error" => "owned_by_tui")
      expect(Process).not_to have_received(:kill)
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).status).not_to eq("stopped")
    end

    describe "a session whose background task still runs (409 tasks_running, stop_tasks)" do
      include TaskDirs

      let(:runtime) { Samagotchi::Tools::TaskRuntime }

      # The session's folder is the tasks' root (its working_directory is Dir.pwd).
      around { |example| with_task_dir { example.run } }

      def start_task(command)
        record, error = runtime.create_task(command)
        raise error if error

        session.messages << { role: "tool_response", content: "[task_create]\ntask_id: #{record.id}" }
        session.save(state_dir: state_dir)
        record
      end

      def call(path, method:, body: nil)
        status, _headers, out = app.call(env_for(path, method: method, body: body))
        [status, JSON.parse(out.first)]
      end

      it "answers a delete 409 tasks_running with the tasks, and ?stop_tasks=true stops them and deletes" do
        record = start_task("sleep 30.51")

        status, json = call("/api/sessions/#{session.id}?force=true", method: "DELETE")
        expect(status).to eq(409)
        expect(json).to include("error" => "tasks_running", "reason" => "tasks_running", "op" => "delete",
                                "session_id" => session.id, "worker_stopped" => false,
                                "detail" => "background tasks it started are still running: sleep 30.51")
        expect(json["tasks"]).to eq("running" => [{ "session_id" => session.id, "id" => record.id, "command" => "sleep 30.51" }],
                                    "unverified" => [], "unreadable" => [])
        expect(File.exist?(Samagotchi::Session.session_file(session.id, state_dir: state_dir))).to be(true)

        status, json = call("/api/sessions/#{session.id}?force=true&stop_tasks=true", method: "DELETE")
        expect(status).to eq(200)
        expect(json["tasks_stopped"]).to eq([{ "session_id" => session.id, "id" => record.id, "command" => "sleep 30.51" }])
        expect(json).to include("tasks_not_stopped" => [], "tasks_ended" => [])
        expect(runtime.load_record(record.id)).to have_attributes(status: "stopped", stop_reason: "stopped_by_user")
      end

      it "answers an archive 409 busy, reason transition_held, in the holder's words while another change holds it" do
        stub_const("Samagotchi::SessionManager::ARCHIVE_LOCK_WAIT", 0.1)
        FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
        taken = Queue.new
        release = Queue.new
        holder = Thread.new do
          Samagotchi::SessionTransition.exclusive([session.id], kind: :delete, state_dir: state_dir) do
            taken << true
            release.pop
          end
        end
        taken.pop

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST")
        expect(status).to eq(409)
        expect(json).to include("error" => "busy", "reason" => "transition_held", "session_id" => session.id,
                                "message" => "session #{session.id[0, 8]} is being deleted; try again in a moment")
        expect(Samagotchi::ArchiveStore.archived?(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))).to be(false)
      ensure
        release&.push(true)
        holder&.join
      end

      it "answers an archive 409 tasks_running (not busy), and {stop_tasks: true} in the body stops them and archives" do
        record = start_task("sleep 30.52")

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST")
        expect(status).to eq(409)
        expect(json).to include("error" => "tasks_running", "op" => "archive")
        expect(json.dig("tasks", "running", 0, "id")).to eq(record.id)

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST", body: JSON.generate(stop_tasks: true))
        expect(status).to eq(200)
        expect(json["tasks_stopped"].map { |t| t["id"] }).to eq([record.id])
        expect(Samagotchi::ArchiveStore.archived?(session_dir)).to be(true)
      end

      it "stops only the tasks named in ?tasks= (the sheet's), refusing on another; tasks alone is ignored" do
        named = start_task("sleep 30.54")
        other = start_task("sleep 30.55")

        status, json = call("/api/sessions/#{session.id}?force=true&tasks=#{named.id},#{other.id}", method: "DELETE")
        expect([status, json["error"]]).to eq([409, "tasks_running"])

        status, json = call("/api/sessions/#{session.id}?force=true&stop_tasks=true&tasks=#{named.id}", method: "DELETE")
        expect([status, json["error"], json["op"]]).to eq([409, "tasks_running", "delete"])
        expect(json.dig("tasks", "running").map { |t| t["id"] }).to contain_exactly(named.id, other.id)
        expect(File.exist?(Samagotchi::Session.session_file(session.id, state_dir: state_dir))).to be(true)
        expect([runtime.load_record(named.id).status, runtime.load_record(other.id).status]).to eq(%w[running running])

        status, json = call("/api/sessions/#{session.id}?force=true&stop_tasks=true&tasks=#{named.id},#{other.id}",
                            method: "DELETE")
        expect(status).to eq(200)
        expect(json["tasks_stopped"].map { |t| t["id"] }).to contain_exactly(named.id, other.id)
      end

      it "says in an archive's 409 how many sessions it hides, and stops only the body's tasks" do
        record = start_task("sleep 30.56")
        Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                        parent_id: session.id).save(state_dir: state_dir)

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST")
        expect([status, json["sessions"]]).to eq([409, 2])

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST", body: JSON.generate(stop_tasks: true, tasks: []))
        expect([status, json["error"], json["sessions"]]).to eq([409, "tasks_running", 2])
        expect(Samagotchi::ArchiveStore.archived?(session_dir)).to be(false)

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST",
                                                                   body: JSON.generate(stop_tasks: true, tasks: [record.id]))
        expect(status).to eq(200)
        expect(json["tasks_stopped"].map { |t| t["id"] }).to eq([record.id])
      end

      it "includes every worker stopped before an archive's task refusal" do
        stopped_workers = [session.id, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"]
        refusal = Samagotchi::SessionManager::ArchiveRefused.new(
          session.id, :tasks_running, sessions: 2, worker_stopped: session.id, stopped_workers: stopped_workers
        )
        allow(Samagotchi::SessionManager).to receive(:archive_session).and_raise(refusal)

        status, json = call("/api/sessions/#{session.id}/archive", method: "POST")

        expect([status, json["sessions"], json["stopped_workers"]]).to eq([409, 2, stopped_workers])
      end

      it "answers a chain delete 409 tasks_running, deleting nothing, for an unnamed task in an older link" do
        older = start_task("sleep 30.57")
        Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
        link = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd,
                                               continues: session.id).tap { |s| s.save(state_dir: state_dir) }

        status, json = call("/api/sessions/#{link.id}/chain?force=true&stop_tasks=true&tasks=", method: "DELETE")

        expect([status, json["error"]]).to eq([409, "tasks_running"])
        expect(json.dig("tasks", "running").map { |t| t["id"] }).to eq([older.id])
        expect([session.id, link.id].map { |sid| Samagotchi::Session.exist?(sid, state_dir: state_dir) }).to eq([true, true])
      end

      it "takes stop_tasks on the chain delete's query too" do
        record = start_task("sleep 30.53")

        status, json = call("/api/sessions/#{session.id}/chain", method: "DELETE")
        expect([status, json["error"]]).to eq([409, "tasks_running"])

        status, json = call("/api/sessions/#{session.id}/chain?stop_tasks=1", method: "DELETE")
        expect(status).to eq(200)
        expect(json["tasks_stopped"].map { |t| t["id"] }).to eq([record.id])
      end
    end

    describe "POST /api/sessions/:id/archive and /unarchive" do
      def archived? = Samagotchi::ArchiveStore.archived?(session_dir)

      it "archives, and the list still carries it, marked archived (the page filters at render)" do
        status, _headers, body = app.call(env_for("/api/sessions/#{session.id[0, 8]}/archive", method: "POST"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to eq("status" => "archived", "session_id" => session.id, "archived" => [session.id],
                                             "stopped" => [], "discarded" => [], "tasks_stopped" => [], "tasks_not_stopped" => [], "tasks_ended" => [])
        expect(archived?).to be(true)
        _status, _headers, list = app.call(env_for("/api/sessions"))
        expect(JSON.parse(list.first).map { |s| [s["id"], s["archived"]] }).to eq([[session.id, true]])

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/unarchive", method: "POST"))
        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to eq("status" => "unarchived", "session_id" => session.id, "unarchived" => [session.id])
        expect(archived?).to be(false)
      end

      it "stops a live idle worker first (bounded wait)" do
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        allow(Samagotchi::SessionManager).to receive(:stop_session) do
          @lock.release
          true
        end

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/archive", method: "POST"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include("stopped" => [session.id])
        expect(Samagotchi::SessionManager).to have_received(:stop_session)
          .with(session.id, state_dir: state_dir, wait: Samagotchi::Web::App::STOP_WAIT_SECONDS)
        expect(archived?).to be(true)
      end

      it "answers 409 busy while a turn runs, owned_by_tui for a one-shot's, and archives nothing" do
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        Samagotchi::Session.load(session.id, state_dir: state_dir).tap { |s| s.status = Samagotchi::Session::STATUS_RUNNING }.save(state_dir: state_dir)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/archive", method: "POST"))
        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => "busy")

        @lock.release
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "tui")
        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/archive", method: "POST"))
        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => "owned_by_tui",
                                                  "detail" => "session #{session.id} is in use by a one-turn chi --non-interactive run or an older chi's terminal; let it finish first")
        expect(archived?).to be(false)
      end

      it "answers 409 scratch for a chi scratch session, 404 for an unknown one" do
        session.scratch = true
        session.save(state_dir: state_dir)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/archive", method: "POST"))
        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => "scratch",
                                                  "detail" => "a scratch session is deleted when you leave; nothing to archive")

        status, = app.call(env_for("/api/sessions/nope/archive", method: "POST"))
        expect(status).to eq(404)
        status, = app.call(env_for("/api/sessions/nope/unarchive", method: "POST"))
        expect(status).to eq(404)
      end
    end

    describe "DELETE /api/sessions/:id" do
      let(:session_file) { File.join(state_dir, "#{session.id}.json") }

      it "deletes the session's file and directory" do
        FileUtils.mkdir_p(File.join(session_dir, "notes"))

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}", method: "DELETE"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to eq("status" => "deleted", "session_id" => session.id, "stopped" => false,
                                             "unarchived" => [], "moved_back" => [], "deleted" => [session.id],
                                             "left_running" => [], "tasks_stopped" => [], "tasks_not_stopped" => [], "tasks_ended" => [])
        expect(File.exist?(session_file)).to be false
        expect(Dir.exist?(session_dir)).to be false
      end

      it "brings back the previous link of a chain it deletes the newest link of, and the hub hears both" do
        Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
        link = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                               continues: session.id).tap { |s| s.save(state_dir: state_dir) }
        allow(hub).to receive(:touch)

        status, _headers, body = app.call(env_for("/api/sessions/#{link.id}?force=true", method: "DELETE"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include("session_id" => link.id, "unarchived" => [session.id])
        expect(Samagotchi::ArchiveStore.archived?(session_dir)).to be false
        expect(hub).to have_received(:touch).with(link.id)
        expect(hub).to have_received(:touch).with(session.id)
      end

      it "takes a plain session's stopped delegate with it, and the hub hears both" do
        child = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                                parent_id: session.id).tap { |s| s.save(state_dir: state_dir) }
        allow(hub).to receive(:touch)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}?force=true", method: "DELETE"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include("deleted" => [child.id, session.id], "left_running" => [])
        expect(Samagotchi::Session.exist?(child.id, state_dir: state_dir)).to be false
        expect(hub).to have_received(:touch).with(child.id)
      end

      it "previews a session in no chain for the sheet: chained false with its link, and lists the feature" do
        child = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                                parent_id: session.id).tap { |s| s.save(state_dir: state_dir) }

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/delete_plan"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include(
          "chained" => false, "session_id" => session.id,
          "link" => include("previous_id" => nil, "earlier" => 0, "later" => 0, "worker" => nil, "refusal" => nil,
                            "delegates" => { "delete" => [child.id], "leave" => [] },
                            "tasks" => { "running" => [], "unverified" => [], "unreadable" => [] })
        )
        _status, _headers, info = app.call(env_for("/api/info"))
        expect(JSON.parse(info.first)["features"]).to include(Samagotchi::Web::App::DELETE_PLAN_FEATURE)
        expect(Samagotchi::Web::App::DELETE_PLAN_FEATURE).to eq("delete_plan_all")
        # A thin client tells an older chi web (which ignores reply_for) by this.
        expect(JSON.parse(info.first)["features"]).to include("reply_for")
      end

      it "previews a folder whose session file is gone, which the delete still takes" do
        FileUtils.mkdir_p(File.join(session_dir, "notes"))
        FileUtils.rm_f(session_file)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/delete_plan"))
        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include("chained" => false, "link" => include("refusal" => nil))

        status, = app.call(env_for("/api/sessions/#{session.id}", method: "DELETE"))
        expect(status).to eq(200)
        expect(Dir.exist?(session_dir)).to be false
      end

      describe "…/chain" do
        let!(:link) do
          Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
          Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                          continues: session.id).tap { |s| s.save(state_dir: state_dir) }
        end

        it "deletes every link, matched before the plain /api/sessions/:id row" do
          status, _headers, body = app.call(env_for("/api/sessions/#{session.id}/chain?force=true", method: "DELETE"))

          expect(status).to eq(200)
          expect(JSON.parse(body.first)).to include("status" => "deleted", "deleted" => [link.id, session.id],
                                                    "left" => [], "cut_off" => false)
          expect(File.exist?(session_file)).to be false
          expect(Samagotchi::Session.exist?(link.id, state_dir: state_dir)).to be false
        end

        it "previews it for the sheet (GET …/delete_plan): the delete's plan, no-store, nothing deleted" do
          status, headers, body = app.call(env_for("/api/sessions/#{link.id}/delete_plan"))

          expect(status).to eq(200)
          expect(headers["Cache-Control"]).to eq("no-store")
          expect(JSON.parse(body.first)).to include("chained" => true, "position" => 2, "size" => 2,
                                                    "link" => include("previous_id" => session.id, "refusal" => nil,
                                                                      "digest" => a_string_matching(/\A[0-9a-f]{16}\z/)),
                                                    "chain" => include("digest" => a_string_matching(/\A[0-9a-f]{16}\z/)))
          expect(Samagotchi::Session.exist?(link.id, state_dir: state_dir)).to be true
        end

        it "answers the usual 404 for delete_plan of a well-formed id with no session" do
          missing = "0123abcd-0000-4000-8000-000000000000"
          status, _headers, body = app.call(env_for("/api/sessions/#{missing}/delete_plan"))

          expect(status).to eq(404)
          expect(JSON.parse(body.first)).not_to include("chained")
        end

        it "says in a delegate_unmovable 409 whether the page can stop the delegate" do
          refusal = Samagotchi::SessionManager::DeleteRefused.new(link.id, :delegate_unmovable, ids: [session.id], detail: "older chi worker")
          allow(Samagotchi::SessionManager).to receive(:delete_session).and_raise(refusal)

          status, _headers, body = app.call(env_for("/api/sessions/#{link.id}?force=true", method: "DELETE"))

          expect(status).to eq(409)
          expect(JSON.parse(body.first)).to include("error" => "delegate_unmovable", "ids" => [session.id], "stoppable" => true)
        end

        it "answers 409 plan_changed with the refusal's message when the expected digest is stale" do
          status, _headers, body = app.call(env_for("/api/sessions/#{link.id}?force=true&expect=stale", method: "DELETE"))
          message = "what this delete would do changed since it was shown; review the new plan and try again"

          expect(status).to eq(409)
          expect(JSON.parse(body.first)).to include("error" => "plan_changed", "reason" => "plan_changed",
                                                    "detail" => message, "message" => message, "session_id" => link.id)
          expect(Samagotchi::Session.exist?(link.id, state_dir: state_dir)).to be true
        end

        it "answers 409 chain_scheduled with the schedule, deleting nothing" do
          entry = Samagotchi::Schedules.new(state_dir: state_dir).add(target: link.id, prompt: "Audit",
                                                                      recurrence: { "every" => "1h" })

          status, _headers, body = app.call(env_for("/api/sessions/#{link.id}/chain?force=true", method: "DELETE"))

          expect(status).to eq(409)
          expect(JSON.parse(body.first)).to include("error" => "chain_scheduled", "schedule_id" => entry.id)
          expect(File.exist?(session_file)).to be true
        end

        it "answers 409 protection_unreadable with the one message when schedules.json is unreadable, and the plan shows it" do
          # The schedules file sits above state_dir, in the run's own TMPDIR: put it back for the next examples.
          path = Samagotchi::Schedules.new(state_dir: state_dir).path
          kept = File.exist?(path) ? File.read(path) : nil
          File.write(path, "{bad")
          words = /\Aschedules\.json is unreadable \(.+\): fix or remove it before deleting sessions\z/

          status, _headers, body = app.call(env_for("/api/sessions/#{link.id}?force=true", method: "DELETE"))

          expect(status).to eq(409)
          expect(JSON.parse(body.first)).to include("error" => "protection_unreadable", "message" => match(words))
          plan = JSON.parse(app.call(env_for("/api/sessions/#{link.id}/delete_plan"))[2].first)
          expect(plan.dig("link", "refusal")).to include("reason" => "protection_unreadable", "message" => match(words))
          expect(Samagotchi::Session.exist?(link.id, state_dir: state_dir)).to be true
        ensure
          kept ? File.write(path, kept) : FileUtils.rm_f(path)
        end
      end

      it "stops a live worker first (bounded wait), then deletes" do
        allow(Samagotchi::SessionManager).to receive(:delete_session).and_call_original
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        allow(Samagotchi::SessionManager).to receive(:stop_session) do
          @lock.release
          true
        end

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}?force=true", method: "DELETE"))

        expect(status).to eq(200)
        expect(JSON.parse(body.first)).to include("stopped" => true)
        expect(Samagotchi::SessionManager).to have_received(:delete_session)
          .with(session.id, state_dir: state_dir, stop: true, wait: Samagotchi::Web::App::STOP_WAIT_SECONDS,
                            revive_previous: true, refuse_continuing: true, expect: nil,
                            running_tasks: Samagotchi::SessionManager::RunningTasks::Policy::REFUSE)
        expect(File.exist?(session_file)).to be false
      end

      it "answers 409 when the worker is still shutting down, and keeps the session" do
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
        allow(Samagotchi::SessionManager).to receive(:stop_session).and_return(false)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}?force=1", method: "DELETE"))

        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => "still_stopping", "reason" => "still_stopping",
                                                  "session_id" => session.id,
                                                  "message" => "session #{session.id}'s worker is still shutting down",
                                                  "detail" => "session #{session.id}'s worker is still shutting down; " \
                                                              "try again in a moment")
        expect(File.exist?(session_file)).to be true
      end

      it "answers 409 for a session a one-turn chi run has open, and signals nothing" do
        @lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "tui")
        allow(Process).to receive(:kill)

        status, _headers, body = app.call(env_for("/api/sessions/#{session.id}", method: "DELETE"))

        expect(status).to eq(409)
        expect(JSON.parse(body.first)).to include("error" => "owned_by_tui",
                                                  "detail" => "session #{session.id} is in use by a one-turn chi --non-interactive run or an older chi's terminal; let it finish first")
        expect(Process).not_to have_received(:kill)
        expect(File.exist?(session_file)).to be true
      end

      it "answers 404 for an unknown session" do
        status, _headers, body = app.call(env_for("/api/sessions/nope", method: "DELETE"))

        expect(status).to eq(404)
        expect(JSON.parse(body.first)).to include("error" => "not_found")
      end
    end
  end

  # Every :session route (App#session_route): a well-formed id with no
  # A path no route takes: the static 404, its code beside the words a
  # remote chi of another version may read (SessionAccess::Remote#missing_route?).
  describe "a path no route takes" do
    let(:state_dir) { Dir.mktmpdir("web-no-route-spec") }
    let(:app) { build_app(manager: Samagotchi::SessionManager, state_dir: state_dir, session_class: Samagotchi::Session) }

    after { FileUtils.rm_rf(state_dir) }

    it "answers 404 not_found with the no_route reason beside the words; a session's 404 has none" do
      status, _headers, body = app.call(env_for("/api/no/such/route"))
      expect(status).to eq(404)
      expect(JSON.parse(body.first)).to eq("error" => "not_found", "detail" => "not found: /api/no/such/route",
                                           "reason" => Samagotchi::SessionAccess::Contract::NO_ROUTE)

      _status, _headers, body = app.call(env_for("/api/sessions/nope", method: "DELETE"))
      expect(JSON.parse(body.first)).not_to have_key("reason")
    end
  end

  # session behind it is the handler's lookup's ArgumentError, a 404.
  describe "an unknown session on every :session route" do
    let(:state_dir) { Dir.mktmpdir("web-unknown-spec") }
    let(:app) { build_app(manager: Samagotchi::SessionManager, state_dir: state_dir, session_class: Samagotchi::Session) }

    after { FileUtils.rm_rf(state_dir) }

    it "answers 404 not_found" do
      id = "#{"a" * 8}-0000-4000-8000-#{"0" * 12}"
      routes = [["GET", "output"], ["POST", "cancel"], ["POST", "tasks/20261020120000-abcdef12/stop"],
                ["POST", "turn/q1/dequeue"], ["GET", "holds"], ["POST", "holds/stop"], ["POST", "stop"],
                ["POST", "restart"], ["POST", "archive"],
                ["POST", "unarchive"], ["POST", "turn", '{"prompt":"hi"}'], ["POST", "command", '{"line":"/model"}'],
                ["GET", "context"], ["GET", "context/pr-1"], ["POST", "context", '{"url":"https://example.com/x"}'],
                ["DELETE", "context/pr-1"], ["GET", nil], ["DELETE", nil]]
      routes.each do |method, tail, body|
        path = ["/api/sessions/#{id}", tail].compact.join("/")
        status, _headers, response = app.call(env_for(path, method: method, body: body))
        expect(status).to eq(404), "#{method} #{path}: #{status} #{response.first}"
        expect(JSON.parse(response.first)["error"]).to eq("not_found"), "#{method} #{path}"
      end
    end
  end

  describe "POST /api/sessions/:id/cancel" do
    it "hands the client's reason to the Bridge (user without one) and echoes the one the Bridge took" do
      app = build_app(state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient)
      allow(app).to receive(:bridge_client).with("s1").and_return(bridge)
      sent = []
      allow(bridge).to receive(:cancel) do |reason:|
        sent << reason
        taken = Samagotchi::Bridge::CANCEL_REASONS.include?(reason) ? reason : "manual"
        Samagotchi::BridgeClient::Response.new(status: 202, body: JSON.generate(status: "cancel_requested", reason: taken))
      end

      replies = ['{"reason":"ctrl_c"}', '{"reason":"<img src=x onerror=alert(1)>"}', "{}", ""].map do |body|
        _status, _headers, out = app.call(env_for("/api/sessions/s1/cancel", method: "POST", body: body))
        JSON.parse(out.first)["reason"]
      end

      expect(replies).to eq(%w[ctrl_c manual user user])
      expect(sent).to eq(["ctrl_c", "<img src=x onerror=alert(1)>", "user", "user"])
    end

    it "passes a turn id on and answers a mismatch as 409 turn_mismatch" do
      app = build_app(state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient)
      allow(app).to receive(:bridge_client).with("s1").and_return(bridge)
      allow(bridge).to receive(:cancel).with(reason: "user", turn_id: "t0")
                                       .and_return(Samagotchi::BridgeClient::Response.new(status: 409, body: '{"error":"turn_mismatch"}'))

      status, _headers, out = app.call(env_for("/api/sessions/s1/cancel", method: "POST", body: '{"reason":"user","turn_id":"t0"}'))

      expect(status).to eq(409)
      expect(JSON.parse(out.first)["error"]).to eq("turn_mismatch")
    end

    it "takes a POST with no body and no Content-Length as empty (curl -X POST)" do
      app = build_app(state_dir: Dir.mktmpdir)
      bridge = instance_double(Samagotchi::BridgeClient)
      allow(app).to receive(:bridge_client).with("s1").and_return(bridge)
      allow(bridge).to receive(:cancel).with(reason: "user")
                                       .and_return(Samagotchi::BridgeClient::Response.new(status: 202, body: '{"reason":"user"}'))
      # WEBrick (through rackup) refuses to read such a body: LengthRequired.
      input = Object.new
      def input.read(*) = raise("LengthRequired")
      env = env_for("/api/sessions/s1/cancel", method: "POST")
      env.delete("CONTENT_LENGTH")
      env["rack.input"] = input

      status, _headers, out = app.call(env)

      expect(status).to eq(202)
      expect(JSON.parse(out.first)["reason"]).to eq("user")
    end
  end

  describe "POST /api/sessions/:id/command/stop" do
    let(:bridge) { instance_double(Samagotchi::BridgeClient) }
    let(:app) do
      build_app(state_dir: Dir.mktmpdir).tap { |app| allow(app).to receive(:bridge_client).with("s1").and_return(bridge) }
    end

    def stop(body)
      status, _headers, out = app.call(env_for("/api/sessions/s1/command/stop", method: "POST", body: body))
      [status, JSON.parse(out.first)]
    end

    def answers(status, body) = allow(bridge).to(receive(:stop_command).with("c1").and_return(Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))))

    it "relays the worker's 202 and 409, names an older worker (501), and wants an id" do
      answers(202, status: "stop_requested", command_id: "c1")
      expect(stop('{"command_id":"c1"}')).to eq([202, { "status" => "stop_requested", "command_id" => "c1", "session_id" => "s1" }])
      answers(409, error: "not_running", command_id: "c1")
      status, json = stop('{"command_id":"c1"}')
      expect([status, json["error"]]).to eq([409, "not_running"])
      answers(404, error: "not_found")
      status, json = stop('{"command_id":"c1"}')
      expect([status, json["error"]]).to eq([501, "not_supported"])
      expect(json["detail"]).to include("can't stop commands")
      expect(stop("{}").first).to eq(400)
    end
  end

  describe "POST /api/sessions/:id/tasks/:task_id/stop" do
    let(:task_id) { "20261004120000-0a1b2c3d" }
    let(:bridge) { instance_double(Samagotchi::BridgeClient) }
    let(:app) do
      build_app(state_dir: Dir.mktmpdir).tap { |app| allow(app).to receive(:bridge_client).with("s1").and_return(bridge) }
    end

    def stop(id = task_id)
      status, _headers, out = app.call(env_for("/api/sessions/s1/tasks/#{id}/stop", method: "POST"))
      [status, JSON.parse(out.first)]
    end

    def reply(status, body) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

    it "relays the stop to the worker and answers with the task's final status" do
      allow(bridge).to receive(:stop_task).with(task_id)
                                          .and_return(reply(200, status: "stopped", stop_reason: "stopped_by_user", task_id: task_id))

      expect(stop).to eq([200, { "status" => "stopped", "stop_reason" => "stopped_by_user", "task_id" => task_id,
                                 "session_id" => "s1" }])
    end

    it "keeps the worker's 404 task_not_found, 409 not_running and 409 not_verified apart from a stale worker's 404" do
      allow(bridge).to receive(:stop_task).and_return(reply(404, error: "task_not_found", task_id: task_id))
      expect(stop).to match([404, hash_including("error" => "task_not_found")])

      allow(bridge).to receive(:stop_task).and_return(reply(409, error: "not_running", status: "completed", task_id: task_id))
      expect(stop).to match([409, hash_including("error" => "not_running", "status" => "completed")])

      allow(bridge).to receive(:stop_task).and_return(reply(409, error: "not_verified", status: "running", task_id: task_id))
      expect(stop).to match([409, hash_including("error" => "not_verified", "status" => "running")])

      allow(bridge).to receive(:stop_task).and_return(reply(404, error: "not_found"))
      expect(stop).to match([501, hash_including("error" => "not_supported")])
    end

    it "answers 503 not_live with no worker" do
      allow(app).to receive(:bridge_client).with("s1").and_return(nil)
      expect(stop).to match([503, hash_including("error" => "not_live")])
    end

    it "answers 400 for an id that isn't a task's, without asking the worker" do
      allow(bridge).to receive(:stop_task)
      ["nope", "20261004120000-0a1b2c3", "..%2F..%2Fx"].each { |bad| expect(stop(bad)).to match([400, hash_including("error" => "invalid_task_id")]) }
      expect(bridge).not_to have_received(:stop_task)
    end
  end

  describe "GET and POST /api/sessions/:id/holds (what the Stop button asks about first)" do
    let(:bridge) { instance_double(Samagotchi::BridgeClient) }
    let(:state_dir) { Dir.mktmpdir("web-holds-spec") }
    let(:app) do
      build_app(state_dir: state_dir).tap { |app| allow(app).to receive(:bridge_client).with("s1").and_return(bridge) }
    end

    # No schedule waits on s1 unless a case says so (Schedules.waiting_on
    # has its own specs; this route only carries its answer).
    before { allow(Samagotchi::Schedules).to receive(:waiting_on).and_return([]) }
    after { FileUtils.rm_rf(state_dir) }

    def holds
      status, _headers, out = app.call(env_for("/api/sessions/s1/holds"))
      [status, JSON.parse(out.first)]
    end

    def stop_holds
      status, _headers, out = app.call(env_for("/api/sessions/s1/holds/stop", method: "POST"))
      [status, JSON.parse(out.first)]
    end

    it "relays the worker's stoppable holds to the page" do
      allow(bridge).to receive(:get).with("holds")
                                    .and_return([200, { "session_id" => "s1", "holds" => [
                                      { "kind" => "reminders", "items" => [{ "id" => "api_health", "label" => "api_health", "detail" => "every 20m" }] },
                                      { "kind" => "delegates", "items" => [{ "id" => "c1c1", "label" => "fix the grip", "detail" => "running a turn" }] }
                                    ] }])

      expect(holds).to eq([200, { "session_id" => "s1", "holds" => [
        { "kind" => "reminders", "items" => [{ "id" => "api_health", "label" => "api_health", "detail" => "every 20m" }] },
        { "kind" => "delegates", "items" => [{ "id" => "c1c1", "label" => "fix the grip", "detail" => "running a turn" }] }
      ], "schedules" => [] }])
    end

    it "answers with nothing to ask about when there is no live worker, so Stop stays one tap" do
      allow(app).to receive(:bridge_client).with("s1").and_return(nil)

      expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => [] }])
    end

    it "answers with nothing for a worker from before the route, or one that did not answer" do
      allow(bridge).to receive(:get).with("holds").and_return([404, { "error" => "not_found" }])
      expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => [] }])

      allow(bridge).to receive(:get).with("holds").and_return([nil, nil])
      expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => [] }])

      allow(bridge).to receive(:get).with("holds").and_return([500, {}])
      expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => [] }])
    end

    # The schedules a stop leaves waiting are read from the files, beside
    # holds (never one of them: an older page would draw it as stoppable), in
    # every 200: a live worker's, no worker's, and the rescue's.
    describe "the schedules the stop leaves waiting" do
      let(:waiting) { [{ id: "ab12cd34ef567890", title: "reflect samagotchi" }] }
      let(:answer) { [{ "id" => "ab12cd34ef567890", "title" => "reflect samagotchi" }] }

      before { allow(Samagotchi::Schedules).to receive(:waiting_on).with("s1", state_dir: state_dir).and_return(waiting) }

      it "rides beside a live worker's holds" do
        allow(bridge).to receive(:get).with("holds").and_return([200, { "holds" => [] }])
        expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => answer }])
      end

      it "is there with no live worker" do
        allow(app).to receive(:bridge_client).with("s1").and_return(nil)
        expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => answer }])
      end

      it "is there when asking the worker fails" do
        allow(bridge).to receive(:get).with("holds").and_raise(Errno::ECONNREFUSED)
        expect(holds).to eq([200, { "session_id" => "s1", "holds" => [], "schedules" => answer }])
      end
    end

    it "runs the worker's stop-all step and answers with what it stopped" do
      allow(bridge).to receive(:stop_holds)
                    .and_return(Samagotchi::BridgeClient::Response.new(status: 200, body: JSON.generate(
                      status: "stopped", session_id: "s1",
                      stopped: { reminders: ["api_health"], tasks: ["npm test"], delegates: ["c1c1"] }
                    )))

      expect(stop_holds).to eq([200, { "status" => "stopped", "session_id" => "s1",
                                       "stopped" => { "reminders" => ["api_health"], "tasks" => ["npm test"],
                                                      "delegates" => ["c1c1"] } }])
    end

    it "answers 503 when the stop-all step has no worker, and 501 for a worker without the route" do
      allow(app).to receive(:bridge_client).with("s1").and_return(nil)
      expect(stop_holds).to match([503, hash_including("error" => "not_live")])

      allow(app).to receive(:bridge_client).with("s1").and_return(bridge)
      allow(bridge).to receive(:stop_holds)
                    .and_return(Samagotchi::BridgeClient::Response.new(status: 404, body: '{"error":"not_found"}'))
      expect(stop_holds).to match([501, hash_including("error" => "not_supported")])
    end

    it "answers 404 for a session that is not there" do
      id = "#{"a" * 8}-0000-4000-8000-#{"0" * 12}"
      real = build_app(state_dir: state_dir, session_class: Samagotchi::Session)

      expect([real.call(env_for("/api/sessions/#{id}/holds"))[0],
              real.call(env_for("/api/sessions/#{id}/holds/stop", method: "POST"))[0]]).to eq([404, 404])
    end
  end

  describe "POST /api/sessions/:id/turn/:enqueued_id/dequeue" do
    let(:bridge) { instance_double(Samagotchi::BridgeClient) }
    let(:app) do
      build_app(state_dir: Dir.mktmpdir).tap { |app| allow(app).to receive(:bridge_client).with("s1").and_return(bridge) }
    end

    def dequeue(id = "e-1", body: '{"client_id":"web:tab-1"}')
      status, _headers, out = app.call(env_for("/api/sessions/s1/turn/#{id}/dequeue", method: "POST", body: body))
      [status, JSON.parse(out.first)]
    end

    def reply(status, body) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

    it "relays the removal with the tab's client id and answers with the removed prompt" do
      allow(bridge).to receive(:dequeue).with(enqueued_id: "e-1", client_id: "web:tab-1")
                                        .and_return(reply(200, status: "removed", enqueued_id: "e-1", prompt: "later"))

      expect(dequeue).to eq([200, { "status" => "removed", "enqueued_id" => "e-1", "prompt" => "later", "session_id" => "s1" }])
    end

    it "keeps the worker's 409s and 404 unknown_enqueued_id apart from a stale worker's 404 not_found" do
      allow(bridge).to receive(:dequeue).and_return(reply(409, error: "already_started", enqueued_id: "e-1"))
      expect(dequeue).to match([409, hash_including("error" => "already_started")])

      allow(bridge).to receive(:dequeue).and_return(reply(409, error: "not_queued", detail: "only a queued one"))
      expect(dequeue).to match([409, hash_including("error" => "not_queued")])

      allow(bridge).to receive(:dequeue).and_return(reply(404, error: "unknown_enqueued_id", enqueued_id: "e-1"))
      expect(dequeue).to match([404, hash_including("error" => "unknown_enqueued_id")])

      allow(bridge).to receive(:dequeue).and_return(reply(404, error: "not_found"))
      expect(dequeue).to match([501, hash_including("error" => "not_supported")])
    end

    it "answers 503 not_live with no worker (a dead worker's queued file is not removed: the next worker runs it)" do
      allow(app).to receive(:bridge_client).with("s1").and_return(nil)
      expect(dequeue).to match([503, hash_including("error" => "not_live")])
    end

    it "takes an empty body (no client id)" do
      allow(bridge).to receive(:dequeue).with(enqueued_id: "e-1", client_id: nil)
                                        .and_return(reply(200, status: "removed", enqueued_id: "e-1", prompt: "x"))
      expect(dequeue(body: "").first).to eq(200)
    end
  end

  describe "POST /api/sessions/:id/answer" do
    it "returns 400 when the question id is missing" do
      app = build_app(state_dir: Dir.mktmpdir)
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"selected":["A"]}')
      )

      expect(status).to eq(400)
      expect(JSON.parse(body.first)).to include("error" => "missing_fields")
    end

    it "reads only id, selected and freeform (no question_id or nested answer alias)" do
      app = build_app(state_dir: Dir.mktmpdir)
      ['{"question_id":"q-1","selected":["A"]}', '{"answer":{"id":"q-1","selected":["A"]}}'].each do |payload|
        status, _headers, body = app.call(env_for("/api/sessions/s1/answer", method: "POST", body: payload))
        expect([status, JSON.parse(body.first)["error"]]).to eq([400, "missing_fields"]), payload
      end
    end

    it "returns 503 not_live when there is no live bridge for the session" do
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(nil))
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-1","selected":["A"]}')
      )

      expect(status).to eq(503)
      expect(JSON.parse(body.first)).to include("error" => "not_live")
    end

    # chi web makes its client from the sidecar for every request: a worker
    # that respawned (another port, another secret) is asked with its own.
    it "names the worker's secret from its sidecar, read again for each request" do
      state_dir = Dir.mktmpdir
      app = build_app(state_dir: state_dir)
      heads = %w[aa bb].map do |pair|
        server = TCPServer.new("127.0.0.1", 0)
        received = Queue.new
        accept_thread = Thread.new do
          loop do
            conn = server.accept
            head = begin
              conn.readpartial(16_384)
            rescue EOFError
              next conn.close # the sidecar's liveness probe sends nothing
            end
            conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
            conn.close
            break received << head
          end
        end
        accept_thread.report_on_exception = false
        worker_locks.each(&:release).clear # the previous worker is gone: the next takes the lock
        hold_worker(File.join(state_dir, "s1"))
        Samagotchi::WorkerSidecar.new(port: server.local_address.ip_port, secret: pair * 32, pid: Process.pid).write(File.join(state_dir, "s1"))

        status, = app.call(env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-1","selected":["A"]}'))
        expect(status).to eq(200)
        pop!(received, "the request").tap { join!(accept_thread, "the fake bridge"); server.close }
      end

      expect(heads[0]).to include("X-Chi-Bridge: #{"aa" * 32}\r\n")
      expect(heads[1]).to include("X-Chi-Bridge: #{"bb" * 32}\r\n")
    end

    it "proxies the answer to the live bridge and returns 200 on success" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      received = nil
      accept_thread = Thread.new do
        conn = server.accept
        request = +""
        request << conn.readpartial(16_384) until request.include?("\r\n\r\n")
        if (m = /Content-Length: (\d+)/i.match(request))
          body_len = m[1].to_i
          body_start = request.index("\r\n\r\n") + 4
          request << conn.readpartial(16_384) while request.bytesize - body_start < body_len
        end
        received = request
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
        conn.close
      end
      accept_thread.report_on_exception = false

      hub = double("session hub", resolve_question: nil)
      app = build_app(state_dir: Dir.mktmpdir, hub: hub)
      allow(app).to receive(:worker_link).and_return(link_at(port))
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-9","selected":["Cats"],"freeform":"meow"}')
      )
      server.close
      join!(accept_thread, "the fake Bridge")

      expect(status).to eq(200)
      expect(JSON.parse(body.first)).to include("status" => "answered", "id" => "q-9")
      expect(hub).to have_received(:resolve_question).with("s1", question_id: "q-9")
      expect(received).to include("POST /session/s1/answer HTTP/1.1")
      expect(received).to include('"id":"q-9"')
      expect(received).to include('"selected":["Cats"]')
      expect(received).to include('"freeform":"meow"')
    end

    it "passes the bridge's 409 through when another client answered first" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      accept_thread = Thread.new do
        conn = server.accept
        conn.readpartial(16_384)
        reply = '{"error":"question_not_pending","detail":"question already answered"}'
        conn.write("HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}")
        conn.close
      end
      accept_thread.report_on_exception = false

      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(port))
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-7","selected":["Dogs"]}')
      )
      server.close
      join!(accept_thread, "the fake Bridge")

      expect(status).to eq(409)
      expect(JSON.parse(body.first)).to include("error" => "question_not_pending", "detail" => "question already answered")
    end

    # Not the route's own 403 (a parent's option refused): a worker that asks for a secret this chi web didn't send.
    it "answers 502 bridge_secret with the restart message for a worker that wants its secret" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      accept_thread = Thread.new do
        conn = server.accept
        conn.readpartial(16_384)
        reply = JSON.generate(error: "bridge_secret", detail: Samagotchi::BridgeSecret.refused("s1"))
        conn.write("HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}")
        conn.close
      end
      accept_thread.report_on_exception = false

      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(port))
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-7","selected":["Dogs"]}')
      )
      server.close
      join!(accept_thread, "the fake Bridge")

      expect(status).to eq(502)
      expect(JSON.parse(body.first)).to include("error" => "bridge_secret", "detail" => Samagotchi::BridgeSecret.refused("s1"))
    end

    # 4.27: any unmapped bridge status used to become 503 not_live, so the page
    # said the session was not running for a failure that wasn't that (a 500
    # in the worker, say). Only a missing or unreachable bridge is 503 now.
    it "answers 502 with the bridge's detail for any other bridge status" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      accept_thread = Thread.new do
        conn = server.accept
        conn.readpartial(16_384)
        reply = '{"error":"internal_error","detail":"the question desk raised"}'
        conn.write("HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}")
        conn.close
      end
      accept_thread.report_on_exception = false

      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:worker_link).and_return(link_at(port))
      status, _headers, body = app.call(
        env_for("/api/sessions/s1/answer", method: "POST", body: '{"id":"q-5","selected":["A"]}')
      )
      server.close
      join!(accept_thread, "the fake Bridge")

      expect(status).to eq(502)
      expect(JSON.parse(body.first)).to include("error" => "bridge_error", "detail" => "the question desk raised")
    end
  end

  describe "POST /api/sessions/:id/question/dismiss" do
    # A one-request Bridge: answers with +status_line+ and +reply+, and
    # records the request it got.
    def serve_bridge_once(status_line, reply)
      server = TCPServer.new("127.0.0.1", 0)
      received = +""
      thread = Thread.new do
        conn = server.accept
        received << conn.readpartial(16_384) until received.include?("\r\n\r\n") && received.end_with?("}")
        conn.write("HTTP/1.1 #{status_line}\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}")
        conn.close
      end
      thread.report_on_exception = false
      [server, thread, received]
    end

    def dismiss(app, body = '{"id":"q-3"}')
      status, _headers, resp = app.call(env_for("/api/sessions/s1/question/dismiss", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    def app_with_bridge(port)
      build_app(state_dir: Dir.mktmpdir).tap { |app| allow(app).to receive(:worker_link).and_return(link_at(port)) }
    end

    it "returns 400 without a question id, and 503 with no live bridge" do
      expect(dismiss(app_with_bridge(nil), "{}")).to match([400, hash_including("error" => "missing_fields")])
      expect(dismiss(app_with_bridge(nil))).to match([503, hash_including("error" => "not_live")])
    end

    it "proxies the dismiss to the live bridge" do
      server, thread, received = serve_bridge_once("200 OK", '{"status":"dismissed","id":"q-3"}')

      status, resp = dismiss(app_with_bridge(server.local_address.ip_port))
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(200)
      expect(resp).to include("status" => "dismissed", "id" => "q-3")
      expect(received).to start_with("POST /session/s1/question/dismiss HTTP/1.1").and include('{"id":"q-3","deadline":')
    end

    it "passes the bridge's 409 through when the question is no longer pending" do
      server, thread, = serve_bridge_once("409 Conflict", '{"error":"question_not_pending","detail":"no pending question q-3"}')

      status, resp = dismiss(app_with_bridge(server.local_address.ip_port))
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(409)
      expect(resp).to include("error" => "question_not_pending")
    end

    it "says so when the session's worker is older than the route" do
      server, thread, = serve_bridge_once("404 Not Found", '{"error":"not_found"}')

      status, resp = dismiss(app_with_bridge(server.local_address.ip_port))
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(501)
      expect(resp).to include("error" => "not_supported")
      expect(resp["detail"]).to match(/restart it: chi sessions stop \S+ && chi --resume \S+/)
    end
  end

  describe "POST /api/sessions/:id/command" do
    def serve_bridge_once(status_line, reply)
      server = TCPServer.new("127.0.0.1", 0)
      received = +""
      thread = Thread.new do
        conn = server.accept
        received << conn.readpartial(16_384) until received.include?("\r\n\r\n") && received.end_with?("}")
        conn.write("HTTP/1.1 #{status_line}\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}")
        conn.close
      end
      thread.report_on_exception = false
      [server, thread, received]
    end

    def command(app, body = '{"line":"/model x","client_id":"web:1"}')
      status, _headers, resp = app.call(env_for("/api/sessions/s1/command", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    def app_with_bridge(port, manager: FakeResponsesManager.new)
      build_app(manager: manager, state_dir: Dir.mktmpdir).tap { |app| allow(app).to receive(:worker_link).and_return(link_at(port)) }
    end

    it "refuses an archived session's command, 409, without waking it" do
      state_dir = Dir.mktmpdir("web-archived-command-spec")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.save(state_dir: state_dir)
      end
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      manager = FakeResponsesManager.new
      app = build_app(manager: manager, state_dir: state_dir)

      status, _headers, resp = app.call(env_for("/api/sessions/#{session.id}/command", method: "POST",
                                                body: '{"line":"/model x","client_id":"web:1"}'))

      expect(status).to eq(409)
      expect(JSON.parse(resp.first)["error"]).to eq("session_archived")
      expect(JSON.parse(resp.first)["detail"]).to include("archived")
      expect(manager.resume_calls).to be_empty
    ensure
      FileUtils.rm_rf(state_dir)
    end

    # The normal run: chi web builds the app with no state_dir (its own
    # default: Session.default_state_dir). The refusal must read the same
    # place, or every command fails on the nil path.
    def cleanup_default_session(session)
      return if session.nil?

      FileUtils.rm_rf(Samagotchi::Session.session_dir(session.id))
      FileUtils.rm_f(Samagotchi::Session.session_file(session.id))
    end

    it "runs a command for an unarchived session with the normal nil state_dir" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap { |s| s.save }
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)

      status, _headers, = app.call(env_for("/api/sessions/#{session.id}/command", method: "POST",
                                                                            body: '{"line":"/model x","client_id":"web:1"}'))

      expect(status).not_to eq(409)
      expect(status).not_to eq(500)
      expect(manager.resume_calls).not_to be_empty
    ensure
      cleanup_default_session(session)
    end

    it "refuses an archived session's command with the normal nil state_dir, 409" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: Dir.pwd).tap do |s|
        s.save
      end
      Samagotchi::ArchiveStore.archive(session.id, state_dir: Samagotchi::Session.default_state_dir)
      manager = FakeResponsesManager.new
      app = build_app(manager: manager)

      status, _headers, resp = app.call(env_for("/api/sessions/#{session.id}/command", method: "POST",
                                                                                body: '{"line":"/model x","client_id":"web:1"}'))

      expect(status).to eq(409)
      expect(JSON.parse(resp.first)["error"]).to eq("session_archived")
      expect(manager.resume_calls).to be_empty
    ensure
      cleanup_default_session(session)
    end

    it "wakes the session's worker and hands the command to its Bridge" do
      manager = FakeResponsesManager.new
      server, thread, received = serve_bridge_once("202 Accepted", '{"status":"accepted","command_id":"c1","session_id":"s1"}')

      status, resp = command(app_with_bridge(server.local_address.ip_port, manager: manager))
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(202)
      expect(resp).to include("command_id" => "c1")
      expect(manager.resume_calls.map(&:first)).to eq(["s1"])
      expect(received).to start_with("POST /session/s1/command HTTP/1.1").and include('{"line":"/model x","client_id":"web:1","deadline":')
    end

    it "gives an older worker its own word for the step-limit card's /more" do
      server, thread, received = serve_bridge_once("202 Accepted", '{"status":"accepted","command_id":"c1","session_id":"s1"}')

      status, = command(app_with_bridge(server.local_address.ip_port), '{"line":"/more yes","client_id":"web:1"}')
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(202)
      expect(received).to include('{"line":"/continue yes","client_id":"web:1"')
    end

    # An owner's script (curl with the owner's token) naming no client_id:
    # named web:unnamed at this seam, as the turn route does, so the worker's
    # CommandIntake never reads a nil sender.
    it "names a command that gives no client_id web:unnamed, as the turn route does" do
      server, thread, received = serve_bridge_once("202 Accepted", '{"status":"accepted","command_id":"c1","session_id":"s1"}')

      status, = command(app_with_bridge(server.local_address.ip_port), '{"line":"/bundle btw"}')
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(202)
      expect(received).to include(%("client_id":"#{Samagotchi::ClientId::WEB_UNNAMED}"))
    end

    it "returns 400 without a line, and 503 with no live bridge" do
      expect(command(app_with_bridge(nil), "{}")).to match([400, hash_including("error" => "missing_fields")])
      expect(command(app_with_bridge(nil))).to match([503, hash_including("error" => "not_live")])
    end

    it "passes the Bridge's 400 through for a line that isn't a session command" do
      server, thread, = serve_bridge_once("400 Bad Request", '{"error":"unknown_command","detail":"not a session command: /nope"}')

      status, resp = command(app_with_bridge(server.local_address.ip_port), '{"line":"/nope"}')
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(400)
      expect(resp).to include("error" => "unknown_command", "detail" => "not a session command: /nope")
    end

    # A worker on an older chi doesn't know a command this chi has (the
    # llm ctx chip's /llm-context against a 0.39.0 worker, 2026-10-08): not
    # "not a session command", but what to do about it, as for a route it
    # doesn't have.
    it "says the worker is older when its Bridge doesn't know one of this chi's own commands" do
      detail = "not a session command: /llm-context strategy stale (known: /model, /help; /help lists them)"
      server, thread, = serve_bridge_once("400 Bad Request", JSON.generate(error: "unknown_command", detail: detail))

      status, resp = command(app_with_bridge(server.local_address.ip_port), '{"line":"/llm-context strategy stale"}')
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(501)
      expect(resp).to include("error" => "not_supported")
      expect(resp["detail"]).to eq("this session's worker runs an older chi and can't run /llm-context; " \
                                   "restart it: chi sessions stop s1 && chi --resume s1 (its turns still work)")
      expect(resp).to include("command" => "/llm-context", "message" => resp["detail"])
    end

    it "says so when the session's worker is older than the route" do
      server, thread, = serve_bridge_once("404 Not Found", '{"error":"not_found"}')

      status, resp = command(app_with_bridge(server.local_address.ip_port))
      join!(thread, "the fake Bridge")
      server.close

      expect(status).to eq(501)
      expect(resp).to include("error" => "not_supported")
      expect(resp["detail"]).to match(/restart it: chi sessions stop \S+ && chi --resume \S+/)
    end

    it "answers 409 while a plain chi owns the session" do
      manager = FakeResponsesManager.new
      def manager.resume_session(id, state_dir: nil) = raise(Samagotchi::SessionManager::OwnedByTUI, id)

      expect(command(app_with_bridge(nil, manager: manager))).to match([409, hash_including("error" => "owned_by_tui")])
    end
  end

  describe "POST /api/sessions/:id/guardrails/wrong" do
    def flag_wrong(app, body = '{"id":"j1"}')
      status, _headers, resp = app.call(env_for("/api/sessions/s1/guardrails/wrong", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    def app_with_worker_response(response)
      app = build_app(state_dir: Dir.mktmpdir)
      allow(app).to receive(:bridge_client).and_return(instance_double(Samagotchi::BridgeClient,
                                                                       mark_system_one_wrong: response))
      app
    end

    it "relays the judgment id to the worker for the owner" do
      response = Samagotchi::BridgeClient::Response.new(status: 200, body: '{"status":"labelled","id":"j1"}')
      app = build_app(state_dir: Dir.mktmpdir)
      client = instance_double(Samagotchi::BridgeClient, mark_system_one_wrong: response)
      allow(app).to receive(:bridge_client).and_return(client)
      expect(client).to receive(:mark_system_one_wrong).with(judgment_id: "j1").and_return(response)

      status, body = flag_wrong(app)

      expect(status).to eq(200)
      expect(body).to include("status" => "labelled", "id" => "j1")
    end

    it "returns 404 when the worker doesn't know the judgment id" do
      response = Samagotchi::BridgeClient::Response.new(status: 404, body: '{"error":"unknown_judgment"}')

      expect(flag_wrong(app_with_worker_response(response))).to eq([
        404, { "error" => "unknown_judgment", "detail" => "unknown System 1 judgment" }
      ])
    end

    it "says when the worker is too old to have the route" do
      response = Samagotchi::BridgeClient::Response.new(status: 404, body: '{"error":"not_found"}')

      expect(flag_wrong(app_with_worker_response(response))).to match([
        501, hash_including("error" => "not_supported")
      ])
    end
  end

  # A worker frozen (a sleeping Mac, SIGSTOP) or too slow: the client's read
  # timed out, or the Bridge read the request after its deadline and dropped
  # it. Either way it didn't run, and the page says so.
  describe "a command, answer, dismissal or cancel the worker didn't take in time" do
    let(:bridge) { instance_double(Samagotchi::BridgeClient) }
    let(:late) { Samagotchi::BridgeClient::Response.new(status: 408, body: '{"error":"deadline_passed"}') }
    let(:app) do
      build_app(manager: FakeResponsesManager.new, state_dir: Dir.mktmpdir).tap do |app|
        allow(app).to receive_messages(live_bridge_client: bridge, bridge_client: bridge)
      end
    end

    def post(path, body)
      status, _headers, resp = app.call(env_for("/api/sessions/s1/#{path}", method: "POST", body: body))
      [status, JSON.parse(resp.first)]
    end

    {
      "a command" => ["command", '{"line":"!echo hi"}', :post_command, "the command was not run"],
      "an answer" => ["answer", '{"id":"q-1","selected":["A"]}', :answer, "the answer was not sent"],
      "a dismissal" => ["question/dismiss", '{"id":"q-1"}', :dismiss_question, "the question was not dismissed"],
      "a cancel" => ["cancel", '{"reason":"user"}', :cancel, "the turn was not cancelled"],
      "a task stop" => ["tasks/20261004120000-0a1b2c3d/stop", "", :stop_task, "the task was not stopped"],
      "a removal" => ["turn/e-1/dequeue", "", :dequeue, "the message was not removed"]
    }.each do |what, (path, body, call, said)|
      it "answers 504 for #{what} the worker timed out on" do
        allow(bridge).to receive(call).and_raise(Errno::ETIMEDOUT)

        expect(post(path, body)).to eq([504, { "error" => "worker_timeout",
                                               "detail" => "the session's worker did not answer, so #{said}" }])
      end

      it "answers 504 for #{what} the worker dropped as past its deadline" do
        allow(bridge).to receive(call).and_return(late)

        expect(post(path, body)).to eq([504, { "error" => "worker_timeout",
                                               "detail" => "the session's worker did not answer, so #{said}" }])
      end

      it "answers 501 for #{what} a worker older than the route refuses, 503 for one that isn't this session's" do
        allow(bridge).to receive(call).and_return(Samagotchi::BridgeClient::Response.new(status: 404, body: '{"error":"not_found"}'))
        expect(post(path, body)).to match([501, hash_including("error" => "not_supported")])

        allow(bridge).to receive(call).and_return(Samagotchi::BridgeClient::Response.new(status: 404, body: '{"error":"unknown_session"}'))
        expect(post(path, body)).to match([503, hash_including("error" => "not_live")])
      end

      it "answers 503 for #{what} the worker refuses the connection to" do
        allow(bridge).to receive(call).and_raise(Errno::ECONNREFUSED)
        expect(post(path, body)).to match([503, hash_including("error" => "not_live")])
      end
    end
  end
end
