# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"
require "support/worker_fixtures"
require "support/test_kernel"
require "support/bridge_parts"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/bridge_client"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/participants_watch"
require "samagotchi/participant_audience"
require "samagotchi/web/app"

# A participant's stream through chi web (App#handle_stream) is the
# worker's participant audience (docs/internals/audiences.md), against a
# real Bridge over TCP: chi web builds the audience's path from the
# principal's grant (never the page's query), passes only an audience
# cursor, pipes the bytes, refuses with fixed words (never a Bridge
# detail), and never falls back to the owner's stream. A revoke ends the
# stream at chi web and in the worker. The owner's stream is the owner's,
# and nothing participant-side breaks it.
RSpec.describe "a participant's stream through chi web (the participant audience)" do
  include BridgeParts
  include WorkerFixtures
  include Samagotchi::Testing::Waiting

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  def owner_token = "owner-token-owner-token-owner-token-owner"

  let(:root) { File.realpath(Dir.mktmpdir("participant-audience-stream")) }
  let(:project) { File.join(root, "proj") }
  let(:state_dir) { File.join(Samagotchi::Paths.state_dir, "sessions") }
  # One clock for chi web's grants and the worker's watch (the expiry case moves it).
  let(:clock) { -> { @now || Time.now } }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir), clock: clock) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: project).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Mallory", state_dir: state_dir) }
  let(:grant) { issued.grant }
  let(:lan_ip) { "192.168.1.55" }
  let(:app) do
    Samagotchi::Web::App.new(state_dir: state_dir, bridge_wait_timeout: 1, grants: grants, lan: { ip: lan_ip, token: owner_token })
  end
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
  # What chi web asked the Bridge for: each stream request's path.
  let(:asked) { [] }

  before do
    FileUtils.mkdir_p(project)
    WebMock.allow_net_connect! if defined?(WebMock)
    hold_worker(session_dir)
    engine.session = session
    allow(Samagotchi::BridgeClient::StreamRequest).to receive(:open).and_wrap_original do |original, **options|
      asked << options[:path]
      original.call(**options)
    end
    @readers = []
  end

  after do
    @readers.each { |reader| reader[:thread].kill }
    @bridge&.stop
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.rm_rf(root)
  end

  def registration(fold: -> { Samagotchi::ParticipantFold.new })
    watch = Samagotchi::ParticipantsWatch.new(session_id: -> { session.id }, state_dir: -> { state_dir }, clock: clock)
    Samagotchi::ParticipantAudience.registration(watch: watch, cwd: project, secrets: -> { [owner_token] },
                                                 session_dir: -> { session_dir }).with(fold: fold)
  end

  # The worker's Bridge, with the participant audience unless +register+ is false.
  def start_bridge(register: true, **options)
    audiences = Samagotchi::Bridge::Audiences.new(poll_interval: 0.05)
    audiences.register(registration(**options)) if register
    @bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: session.id,
                                     heartbeat_interval: 0.2, audiences: audiences).start
  end

  def env_for(path, token)
    Rack::MockRequest.env_for(path).tap do |env|
      env["HTTP_HOST"] = "#{lan_ip}:4567"
      env["REMOTE_ADDR"] = "192.168.1.20"
      env["HTTP_AUTHORIZATION"] = "Bearer #{token}"
    end
  end

  def call(path, token: issued.token, headers: {})
    env = env_for(path, token)
    headers.each { |key, value| env[key] = value }
    app.call(env)
  end

  # Opens a stream through chi web and reads it on a thread.
  # @return [Hash] {status:, out: -> { text so far }, thread:}
  def open_stream(query = "", token: issued.token, headers: {})
    status, _headers, body = call("/api/sessions/#{session.id}/stream#{query}", token: token, headers: headers)
    return { status: status, out: -> { body.join }, thread: Thread.new {} } unless status == 200

    out = +""
    lock = Mutex.new
    thread = Thread.new { body.each { |chunk| lock.synchronize { out << chunk } } }
    thread.report_on_exception = false
    { status: status, out: -> { lock.synchronize { out.dup } }, thread: thread }.tap { |reader| @readers << reader }
  end

  def wait_text(reader, text)
    wait_for("#{text} in the stream", seen: reader[:out]) { reader[:out].call.include?(text) }
  end

  def audience_asks = asked.grep(%r{/audience/})

  def log = engine.event_log

  it "asks the Bridge for the grant's own audience; nothing of the page's query but an audience cursor reaches it" do
    start_bridge
    other = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Eve", state_dir: state_dir).grant
    reader = open_stream("?viewer=#{other.id}&raw=1&client_id=tui:1&snapshot=1&from_seq=0")
    expect(reader[:status]).to eq(200)
    wait_text(reader, "event: snapshot")

    expect(asked).to eq(["/session/#{session.id}/audience/participant/stream?viewer=#{grant.id}"])
    log.notify({ type: :turn_started, prompt: "hello", turn_id: "t1", origin: { client_id: "web:tab" } })
    wait_text(reader, "event: turn_started")
  end

  it "passes a <seq>-<epoch> cursor on (from_seq or Last-Event-ID), and drops a plain seq or anything else" do
    start_bridge
    { "?from_seq=0" => nil, "?from_seq=12" => nil, "?from_seq=12-abc%0D%0Ax" => nil, "?from_seq=12-abc" => "12-abc" }.each do |query, cursor|
      asked.clear
      reader = open_stream(query)
      expect(reader[:status]).to eq(200), query
      wait_for("the stream's first frame (#{query})", seen: reader[:out]) { reader[:out].call.include?("event:") }
      expected = Samagotchi::BridgeClient.audience_path("participant", "stream", viewer: grant.id, from_seq: cursor)
      expect(asked).to eq(["/session/#{session.id}/#{expected}"]), query
    end
    asked.clear
    reader = open_stream("?from_seq=0", headers: { "HTTP_LAST_EVENT_ID" => "7-abc" })
    wait_for("the reset frame", seen: reader[:out]) { reader[:out].call.include?("event:") }
    expect(asked).to eq(["/session/#{session.id}/audience/participant/stream?viewer=#{grant.id}&from_seq=7-abc"])
  end

  it "refuses with fixed words when the worker serves no participant audience, and never asks the Bridge" do
    start_bridge(register: false)
    status, _headers, body = call("/api/sessions/#{session.id}/stream?from_seq=0")
    expect([status, JSON.parse(body.join)])
      .to eq([503, { "error" => "no_audience", "detail" => Samagotchi::ParticipantMessages::NO_AUDIENCE }])
    expect(asked).to eq([])
  end

  it "refuses a Bridge's 404 with the same words, its detail never passed on" do
    start_bridge(register: false)
    # A sidecar that names the audience its Bridge doesn't serve.
    sidecar = Samagotchi::WorkerSidecar.read(session_dir)
    sidecar.with(audiences: { "participant" => 1 }).write(session_dir)
    status, _headers, body = call("/api/sessions/#{session.id}/stream")
    expect(audience_asks.size).to eq(1)
    expect([status, JSON.parse(body.join)])
      .to eq([503, { "error" => "no_audience", "detail" => Samagotchi::ParticipantMessages::NO_AUDIENCE }])
  end

  it "answers any other Bridge refusal with fixed words, never its detail" do
    start_bridge
    allow_any_instance_of(Samagotchi::BridgeClient).to receive(:open_stream).and_wrap_original do |original, **options|
      next original.call(**options) unless options[:path]

      Samagotchi::BridgeClient::StreamOpen::Refused.new(reason: :other, detail: "BRIDGE-DETAIL /home/owner", status: 500)
    end
    status, _headers, body = call("/api/sessions/#{session.id}/stream")
    expect(status).to eq(502)
    expect(JSON.parse(body.join)).to include("error" => "bridge_error")
    expect(body.join).not_to include("BRIDGE-DETAIL")
  end

  it "streams the owner's own stream to the owner, with its query" do
    start_bridge
    reader = open_stream("?from_seq=0&client_id=web:tab", token: owner_token)
    expect(reader[:status]).to eq(200)
    log.notify({ type: :turn_started, prompt: "owner's", turn_id: "t1", origin: { client_id: "web:tab" } })
    wait_text(reader, "owner's")
    expect(asked).to eq(["/session/#{session.id}/stream?from_seq=0&client_id=web:tab"])
  end

  describe "a revoke or the expiry mid-turn" do
    {
      "a revoke" => ->(spec) { Samagotchi::Participants.revoke(spec.grants, session_id: spec.session.id, id: spec.grant.id, by: "owner", state_dir: spec.state_dir) },
      "the expiry" => ->(spec) { spec.travel_past_expiry }
    }.each do |what, ending|
      it "ends the participant's stream within a second after #{what}, sends no frame after it, detaches the audience; a reconnect is refused" do
        start_bridge
        reader = open_stream
        wait_text(reader, "event: snapshot")
        log.notify({ type: :turn_started, prompt: "go", turn_id: "t1", origin: { client_id: "web:tab" } })
        log.notify({ type: :generation_chunk, text: "BEFORE-END\n", iteration: 1 })
        wait_text(reader, "BEFORE-END")
        expect(@bridge.audiences.instance("participant", grant.id)).not_to be_nil

        ended = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        ending.call(self)
        log.notify({ type: :generation_chunk, text: "AFTER-END\n", iteration: 1 })
        log.notify({ type: :turn_completed, turn_id: "t1" })
        expect(reader[:thread].join(1.5)).not_to be_nil
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - ended).to be < 1.0
        expect(reader[:out].call).not_to include("AFTER-END")
        wait_for("the audience detached", timeout: 1.5) { @bridge.audiences.instance("participant", grant.id).nil? }

        status, _headers, body = call("/api/sessions/#{session.id}/stream")
        expect(status).to eq(401)
        expect(JSON.parse(body.join)["error"]).to eq(what == "a revoke" ? "token_revoked" : "token_expired")
      end
    end
  end

  # The time past the grant's expires_at, for chi web (Grants) and the worker (ParticipantsWatch) alike.
  def travel_past_expiry
    @now = Time.parse(grant.expires_at) + 60
  end

  describe "the participant's show (GET /api/sessions/:id)" do
    # A finished turn as the Engine ends it: its messages appended, the
    # end with its kept range, in one hold of the log.
    def finished_turn(id, prompt, reply)
      log.notify({ type: :turn_started, prompt: prompt, turn_id: id, origin: { client_id: "web:tab" } })
      log.notify({ type: :generation_chunk, text: reply, iteration: 1 })
      log.synchronize do
        from = session.messages.size
        session.messages = session.messages + [{ role: "user", content: prompt, turn_id: id }, { role: "model", content: reply }]
        log.notify({ type: :turn_completed, turn_id: id, kept_from: from, kept_to: session.messages.size })
      end
    end

    def show(token: issued.token)
      status, _headers, body = call("/api/sessions/#{session.id}", token: token)
      [status, JSON.parse(body.join)]
    end

    it "reads their audience's snapshot (never the owner's): the finished turns as their view on disk keeps them, the running turn once, the audience's cursor" do
      gets = []
      allow_any_instance_of(Samagotchi::BridgeClient).to receive(:get_response).and_wrap_original do |original, path|
        gets << path
        original.call(path)
      end
      start_bridge
      show # attaches the audience
      finished_turn("t1", "first ask", "First answer.\n")
      finished_turn("t2", "second ask", "Second answer.\n")
      log.notify({ type: :turn_started, prompt: "third ask", turn_id: "t3", origin: { client_id: "web:tab" } })
      log.notify({ type: :generation_chunk, text: "Working on it.\n", iteration: 1 })
      wait_for("the running turn in the audience") { show.last["current_turn"]&.fetch("turn_id", nil) == "t3" }
      # The worker saves the session at each turn's end: the drawings' source.
      session.save(state_dir: state_dir)

      status, live = show
      expect(status).to eq(200)
      expect(live["live_read"]).to eq("ok")
      expect(live["messages"].filter_map { |m| m["turn_id"] }).to eq(%w[t1 t2])
      expect(live["replay"].map { |e| e["type"] }).to eq(%w[turn_started generation_chunk])
      expect(live["last_event_id"]).to match(/\A\d+-\h+\z/)
      expect(live["last_event_id"]).not_to end_with(@bridge.epoch.to_s)
      expect(gets.grep(/\Asnapshot/)).to eq([])

      # The same finished turns with no worker: the participant's view on
      # disk, as the worker wrote it at its last settle, with the line saying so.
      @bridge.stop
      @bridge = nil
      _status, file = show
      expect(file["live_read"]).to eq("none")
      expect(file.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::LAST_VISIT)
      shown = ->(body) { body["messages"].map { |m| m.slice("role", "content", "turn_id", "drawn") } }
      expect(shown.call(file)).to eq(shown.call(live))
      expect(file["turn_drawings"]&.keys).to eq(live["turn_drawings"]&.keys)
    end
  end

  it "keeps the owner's stream and show whole while the participant's audience fails (its fold raises)" do
    start_bridge(fold: -> { raise "PARTICIPANT-SIDE BOOM" })
    owner = open_stream("?from_seq=0", token: owner_token)
    participant = call("/api/sessions/#{session.id}/stream")
    expect(participant.first).to be >= 500
    expect(participant.last.join).not_to include("BOOM")

    log.notify({ type: :turn_started, prompt: "owner keeps going", turn_id: "t1", origin: { client_id: "web:tab" } })
    wait_text(owner, "owner keeps going")
    show_status, _headers, show = call("/api/sessions/#{session.id}", token: owner_token)
    expect(show_status).to eq(200)
    expect(JSON.parse(show.join)["live_read"]).to eq("ok")
    participant_show = call("/api/sessions/#{session.id}")
    expect(participant_show.first).to eq(200)
    expect(participant_show.last.join).not_to include("BOOM")
  end
end
