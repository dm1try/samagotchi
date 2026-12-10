# frozen_string_literal: true

require "spec_helper"
require "json"
require "socket"
require "tmpdir"
require "fileutils"
require "rack/mock"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/session_lifecycle"
require_relative "../support/worker_links"

# chi web's POST /api/sessions/:id/command for a private command: held: true
# (the answer in the reply, relayed as it is), values:, the link facts chi
# web adds itself, and wake: false (a look starts nothing: its answer per
# lifecycle state).
RSpec.describe Samagotchi::Web::App, "a held command" do
  include WorkerLinks

  let(:state_dir) { Dir.mktmpdir("web-held-command") }
  let(:manager) do
    Class.new do
      attr_reader :resume_calls

      def initialize = @resume_calls = []
      def resume_session(id, state_dir: nil) = (@resume_calls << id) && nil
      def session_owner(_id, state_dir: nil) = nil
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd).tap { |s| s.save(state_dir: state_dir) }
  end

  after { FileUtils.rm_rf(state_dir) }

  def build_app(port: nil)
    described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0).tap do |app|
      link = port ? live_link(Samagotchi::WorkerSidecar.new(port: port, secret: "5e" * 32)) : none_link
      allow(app).to receive(:worker_link).and_return(link)
    end
  end

  def post(app, body, id: session.id)
    env = Rack::MockRequest.env_for("/api/sessions/#{id}/command", "HTTP_HOST" => "127.0.0.1:4567", method: "POST",
                                                                    input: JSON.generate(body))
    status, _headers, resp = app.call(env)
    [status, JSON.parse(resp.first)]
  end

  # A Bridge that answers one request with +status_line+ and +reply+ (nil:
  # closes without a word, as a worker that leaves mid-wait).
  def serve_once(status_line, reply)
    server = TCPServer.new("127.0.0.1", 0)
    received = +""
    thread = Thread.new do # thread-ok: the fake Bridge's one answer, joined by each example
      conn = server.accept
      received << conn.readpartial(16_384) until received.include?("\r\n\r\n") && received.end_with?("}")
      conn.write("HTTP/1.1 #{status_line}\r\nContent-Type: application/json\r\nContent-Length: #{reply.bytesize}\r\n\r\n#{reply}") if reply
      conn.close
    end
    thread.report_on_exception = false
    [server, thread, received]
  end

  def relayed(status_line, reply, body)
    server, thread, received = serve_once(status_line, reply)
    answer = post(build_app(port: server.local_address.ip_port), body)
    join!(thread, "the fake Bridge")
    server.close
    [*answer, JSON.parse(received.split("\r\n\r\n", 2).last)]
  end

  describe "the relay" do
    let(:held) { { line: "/pshare", client_id: "web:1", held: true, values: { name: "Alex" } } }

    it "passes the held answer through, and adds its own link facts, never the page's" do
      answer = '{"status":"ok","output":"invited","field":null,"reply":null}'
      status, body, sent = relayed("200 OK", answer, held.merge(web: { origin: "https://evil.example", base: "http://evil/" }))

      expect([status, body]).to eq([200, { "status" => "ok", "output" => "invited", "field" => nil, "reply" => nil }])
      expect(sent).to include("line" => "/pshare", "held" => true, "values" => { "name" => "Alex" })
      expect(sent["web"]).to eq("origin" => nil, "identity_header" => nil, "base" => "http://127.0.0.1:4567/", "lan" => false)
      expect(manager.resume_calls).to eq([session.id])
    end

    it "draws a reply's body and warning as HTML, and its secret's QR code only when it asks for one" do
      reply = { title: nil, body: "**Two** here", warn: "Anyone with the link <b>joins</b>", rows: [], actions: [],
                secret: { text: "https://h/j/abc", label: "Alex's link", note: nil, qr: true } }
      status, body, = relayed("200 OK", JSON.generate(status: "ok", output: "", field: nil, reply: reply), held)

      expect(status).to eq(200)
      drawn = body["reply"]
      expect(drawn).to include("body" => "**Two** here", "rows" => [], "actions" => [])
      # As a card's body_html (markdown's HTML, or the text escaped when it is off): never the raw tag.
      expect(drawn["body_html"]).to eq(build_app.send(:card_body_html, "**Two** here")).and include("Two")
      expect(drawn["warn_html"]).to eq(build_app.send(:card_body_html, reply[:warn])).and include("Anyone with the link")
      expect(drawn["warn_html"]).not_to include("<b>joins")
      expect(drawn["secret"]).to include("text" => "https://h/j/abc", "label" => "Alex's link", "qr" => true)
      expect(drawn["secret"]["qr_svg"]).to start_with("<svg")

      unasked = reply.merge(body: nil, warn: nil, secret: reply[:secret].merge(qr: false))
      _, plain, = relayed("200 OK", JSON.generate(status: "ok", output: "", field: nil, reply: unasked), held)
      expect(plain["reply"]).to include("body_html" => "", "warn_html" => "")
      expect(plain["reply"]["secret"]).not_to have_key("qr_svg")
    end

    it "keeps only Plugin::Reply's secret keys: a worker's own qr_svg (or any other key) never reaches the page" do
      secret = { text: "https://h/j/abc", label: nil, note: nil, qr: false, qr_svg: "<svg onload=alert(1)>", extra: "x" }
      reply = { title: nil, body: nil, warn: nil, rows: [], actions: [], secret: secret }
      _, body, = relayed("200 OK", JSON.generate(status: "ok", output: "", field: nil, reply: reply), held)

      expect(body["reply"]["secret"]).to eq("text" => "https://h/j/abc", "label" => nil, "note" => nil, "qr" => false)

      _, asked, = relayed("200 OK", JSON.generate(status: "ok", output: "", field: nil,
                                                  reply: reply.merge(secret: secret.merge(qr: true))), held)
      expect(asked["reply"]["secret"].keys).to contain_exactly("text", "label", "note", "qr", "qr_svg")
      expect(asked["reply"]["secret"]["qr_svg"]).to start_with("<svg")
      expect(asked["reply"]["secret"]["qr_svg"]).not_to include("onload")
    end

    it "keeps a secret no QR code holds, drawn without its code: never a 500, never lost" do
      long = "https://h/j/#{"a" * 3000}"
      reply = { title: nil, body: nil, warn: nil, rows: [], actions: [], secret: { text: long, label: nil, note: nil, qr: true } }
      status, body, = relayed("200 OK", JSON.generate(status: "ok", output: "", field: nil, reply: reply), held)

      expect(status).to eq(200)
      expect(body["reply"]["secret"]).to include("text" => long, "qr" => true)
      expect(body["reply"]["secret"]).not_to have_key("qr_svg")
    end

    it "uses its own public URL and identity header for the facts" do
      app = build_app
      app.instance_variable_set(:@public_url, Samagotchi::Web::PublicUrl.from_config(url: "https://chi.example.com",
                                                                                     identity_header: "X-Email"))
      req = Rack::Request.new(Rack::MockRequest.env_for("/", "HTTP_HOST" => "127.0.0.1:4567"))
      expect(app.send(:held_web, req)).to eq(origin: "https://chi.example.com", identity_header: "X-Email",
                                             base: "https://chi.example.com/", lan: true)
    end

    it "keeps a public command's answers as they were: a 409 or a silent worker is 502" do
      status, body, = relayed("409 Conflict", '{"error":"busy","detail":"a turn runs"}', line: "/model x", client_id: "web:1")
      expect([status, body["error"], body["detail"]]).to eq([502, "bridge_error", "a turn runs"])
      status, body, = relayed("200 OK", nil, line: "/model x", client_id: "web:1")
      expect([status, body["error"]]).to eq([502, "bridge_error"])
    end

    it "sends a public command no facts" do
      _, _, sent = relayed("202 Accepted", '{"status":"accepted","command_id":"c1"}', line: "/model x", client_id: "web:1")
      expect(sent.keys).not_to include("held", "web", "values", "wake")
    end

    {
      ["409 Conflict", '{"error":"private_busy","detail":"/pshare: 4 run already; try again in a moment"}'] => 409,
      ["504 Gateway Timeout", '{"error":"command_timeout","detail":"/pshare did not answer within 10 s"}'] => 504,
      ["403 Forbidden", '{"error":"command_not_permitted","detail":"no"}'] => 403
    }.each do |(line, reply), code|
      it "passes #{code} through with its words" do
        status, body, = relayed(line, reply, held)
        expect([status, body]).to eq([code, JSON.parse(reply)])
      end
    end

    # The worker left (a restart, an exit, a crash) during the wait: the
    # run's answer is lost as a timeout's is, so the same lost-answer words.
    it "says the answer is lost when the worker left during the wait, not 'answered 0'" do
      status, body, = relayed("200 OK", nil, held)
      expect([status, body["error"], body["detail"]])
        .to eq([503, "not_live", Samagotchi::PrivateRun.cut_words("/pshare")])
    end
  end

  describe "wake: false" do
    let(:look) { { line: "/participants", client_id: "web:1", held: true, wake: false } }

    def in_state(state, link: nil)
      presence = instance_double(Samagotchi::WorkerPresence, link: link)
      reading = Samagotchi::SessionLifecycle::Reading.new(state: state, presence: presence, continuing: nil, transitioning: false)
      allow(Samagotchi::SessionLifecycle).to receive(:read).and_return(reading)
    end

    it "has an answer for every lifecycle state" do
      expect(described_class::UNWOKEN.keys).to match_array(Samagotchi::SessionLifecycle::STATES)
    end

    {
      idle: [409, { "error" => "not_running", "state" => "idle" }],
      leaving: [409, { "error" => "not_running", "state" => "leaving" }],
      stopped: [409, { "error" => "not_running", "stopped" => true, "state" => "stopped" }],
      stopping: [409, { "error" => "not_running", "stopped" => true, "state" => "stopping" }],
      booting: [409, { "error" => "starting", "state" => "booting" }],
      starting: [409, { "error" => "starting", "state" => "starting" }],
      stopped_starting: [409, { "error" => "starting", "state" => "stopped_starting" }],
      deleting: [503, { "error" => "not_live" }],
      booting_stuck: [503, { "error" => "not_live" }],
      absent: [404, { "error" => "unknown_session" }],
      tui_owned: [409, { "error" => "owned_by_tui" }],
      archived_starting: [409, { "error" => "session_archived" }]
    }.each do |state, (code, fields)|
      it "answers #{state} with #{code} #{fields["error"]} at once, starting nothing" do
        in_state(state)
        status, body = post(build_app, look)
        expect(status).to eq(code)
        expect(body).to include(fields)
        expect(manager.resume_calls).to be_empty
      end
    end

    it "answers skew with the worker's own words, 409 worker_newer" do
      sidecar = Samagotchi::WorkerSidecar.new(port: 1, secret: "5e" * 32)
      in_state(:skew, link: Samagotchi::WorkerLink::Skew.new(sidecar: sidecar, owner: nil, reason: :protocol))
      status, body = post(build_app, look)
      expect([status, body["error"], body["detail"]]).to eq([409, "worker_newer", "its worker runs a newer chi: restart chi web or update this chi"])
    end

    it "relays to a live worker with no wait, and never resumes" do
      in_state(:live)
      server, thread, = serve_once("200 OK", '{"status":"ok","output":"list","field":null,"reply":null}')
      status, = post(build_app(port: server.local_address.ip_port), look)
      join!(thread, "the fake Bridge")
      server.close
      expect(status).to eq(200)
      expect(manager.resume_calls).to be_empty
    end

    it "refuses a scratch session as its terminal's, before the lifecycle" do
      session.scratch = true
      session.save(state_dir: state_dir)
      expect(Samagotchi::SessionLifecycle).not_to receive(:read)
      status, body = post(build_app, look)
      expect([status, body["error"], body["scratch"]]).to eq([409, "owned_by_tui", true])
    end

    # Read from disk, not stubbed: a session with no worker is idle; the
    # look leaves its stop mark, starting marker and files as they were.
    it "reads a real idle and stopped session, touching nothing" do
      dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      before = Dir.glob("#{state_dir}/**/*", File::FNM_DOTMATCH).to_h { |path| [path, File.mtime(path)] }

      expect(post(build_app, look)).to match([409, hash_including("error" => "not_running", "state" => "idle")])
      expect(Dir.glob("#{state_dir}/**/*", File::FNM_DOTMATCH).to_h { |path| [path, File.mtime(path)] }).to eq(before)

      Samagotchi::Session.mark_stopped(session.id, state_dir: state_dir)
      marked = Dir.glob("#{state_dir}/**/*", File::FNM_DOTMATCH).to_h { |path| [path, File.mtime(path)] }
      expect(post(build_app, look)).to match([409, hash_including("error" => "not_running", "stopped" => true)])
      expect(Dir.glob("#{state_dir}/**/*", File::FNM_DOTMATCH).to_h { |path| [path, File.mtime(path)] }).to eq(marked)
      expect(manager.resume_calls).to be_empty
    end
  end
end
