# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "support/worker_fixtures"
require "support/test_kernel"
require "support/bridge_parts"
require "support/toy_audience"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"

# The audience seam (docs/internals/audiences.md) against a real Bridge
# over TCP, with the toy audience (spec/support/toy_audience.rb): no
# production audience is registered in P1.1.
RSpec.describe "Bridge audiences" do
  include BridgeParts
  include WorkerFixtures

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:state_dir) { File.join(Dir.mktmpdir, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:client) { test_client }
  let(:kernel) { test_kernel(client: client) }

  before do
    @bridges = []
    @clients = []
    WebMock.allow_net_connect! if defined?(WebMock)
  end

  after do
    @clients.each(&:stop)
    @bridges.each(&:stop)
    WebMock.disable_net_connect! if defined?(WebMock)
  end

  # A Bridge on a real Engine whose session holds +messages+; the toy
  # registrations given. Returns the Bridge; @engine, @session, @port,
  # @secret name its parts.
  def start_bridge(*registrations, messages: [], poll_interval: 0.05, feed_capacity: nil, heartbeat_interval: 0.2, call_budget: nil)
    @engine = Samagotchi::Engine.new(client: client, kernel: kernel)
    @session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
    @session.messages = messages
    @engine.session = @session
    hold_worker(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir))
    audiences = Samagotchi::Bridge::Audiences.new(poll_interval: poll_interval, **(feed_capacity ? { feed_capacity: feed_capacity } : {}),
                                                  **(call_budget ? { call_budget: call_budget } : {}))
    registrations.each { |registration| audiences.register(registration) }
    bridge = Samagotchi::Bridge.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id,
                                    heartbeat_interval: heartbeat_interval, audiences: audiences).start
    @bridges << bridge
    sidecar = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")))
    @port, @secret = sidecar.values_at("port", "secret")
    @sidecar = sidecar
    bridge
  end

  def toy_client
    ToyAudience::Client.new(@port, @secret).tap { |c| @clients << c }
  end

  def path(sink, viewer: "v1", name: "toy", **query)
    params = viewer ? { viewer: viewer, **query } : query
    "/session/#{@session.id}/audience/#{name}/#{sink}#{"?#{URI.encode_www_form(params)}" unless params.empty?}"
  end

  def get(sink, **opts) = toy_client.get(path(sink, **opts))

  def stream(cursor: nil, **opts)
    toy_client.stream(path("stream", **opts, **(cursor ? { from_seq: cursor } : {})))
  end

  def observers = @engine.event_log.instance_variable_get(:@observers).size

  def audience_threads = Thread.list.select { |t| t.alive? && t.name.to_s.start_with?("audience") }

  # One owner turn, as the Engine emits it: its start and a chunk, then the
  # session's messages replaced and the end event (with its kept range) in
  # one step of the event log (Engine#end_turn).
  def owner_turn(turn_id, prompt: "hi", reply: "ok", display_pending: false)
    log = @engine.event_log
    log.notify(type: :turn_started, turn_id: turn_id, prompt: prompt)
    log.notify(type: :generation_chunk, iteration: 1, text: reply)
    end_turn(turn_id, prompt: prompt, reply: reply, display_pending: display_pending)
  end

  def end_turn(turn_id, prompt: "hi", reply: "ok", display_pending: false)
    log = @engine.event_log
    log.synchronize do
      from = @session.messages.size
      @session.messages = @session.messages + [{ role: "user", content: prompt, turn_id: turn_id }, { role: "assistant", content: reply }]
      event = { type: :turn_completed, turn_id: turn_id, kept_from: from, kept_to: @session.messages.size }
      event[:display_pending] = true if display_pending
      log.notify(event)
    end
  end

  def history(*turns)
    turns.flat_map { |id, prompt, reply| [{ role: "user", content: prompt, turn_id: id }, { role: "assistant", content: reply }] }
  end

  def settled?(turn_id, contents)
    status, body = get("turn", turn_id: turn_id)
    status == 200 && body["items"].map { |item| item["content"] } == contents
  end

  describe "pay nothing" do
    it "adds no subscriber and no thread to a Bridge with no audience registered" do
      bridge = start_bridge
      before = observers
      bridge.audiences_tick
      expect(observers).to eq(before)
      expect(audience_threads).to be_empty
      expect(@sidecar).not_to have_key("audiences")
      expect(get("snapshot")).to eq([404, { "error" => "no_audience" }])
    end

    it "adds none for a registered audience until a viewer is active" do
      active = false
      bridge = start_bridge(ToyAudience.registration(active: ->(_viewer) { active }))
      before = observers
      bridge.audiences_tick
      expect(observers).to eq(before)
      expect(audience_threads).to be_empty
      expect(@sidecar["audiences"]).to eq("toy" => 1)

      active = true
      bridge.audiences_tick
      expect(observers).to eq(before + 1)
      expect(audience_threads.size).to eq(1)
    end
  end

  describe "attach, backfill, settle" do
    it "backfills the finished turns at attach and settles each turn at its end" do
      bridge = start_bridge(ToyAudience.registration, messages: history(%w[t1 first one]))
      bridge.audiences_tick

      status, snap = get("snapshot")
      expect(status).to eq(200)
      expect(snap["items"].map { |item| item["content"] }).to eq(%w[first one])
      expect(snap["event_id"]).to match(/\A\d+-\h+\z/)
      expect(snap["event_id"]).not_to end_with("-#{bridge.epoch}")

      live = stream(cursor: snap["event_id"])
      owner_turn("t2", prompt: "second", reply: "two")
      frames = live.wait_frames(4)
      expect(frames.map(&:event)).to eq(%w[turn_started generation_chunk turn_completed turn_settled])
      expect(frames.last.data).to include("type" => "turn_settled", "turn_id" => "t2")
      expect(frames.map { |f| f.id.split("-").first.to_i }).to eq((1..4).map { |n| snap["event_seq"] + n })
      expect(settled?("t2", %w[second two])).to be(true)
    end

    it "attaches on an ask mid-turn: the running turn is settled at its end" do
      start_bridge(ToyAudience.registration)
      @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "running")

      expect(get("snapshot").first).to eq(200)
      end_turn("t1", prompt: "running", reply: "done")
      wait_for("t1 settled") { settled?("t1", %w[running done]) }
    end

    it "settles a turn whose answer display is pending at the answer_display, else at the next turn's start" do
      start_bridge(ToyAudience.registration)
      get("snapshot")
      owner_turn("t1", reply: "plain", display_pending: true)
      @engine.event_log.synchronize do
        last = @session.messages.last.merge(content: "displayed")
        @session.messages = @session.messages[0...-1] + [last]
        @engine.event_log.notify(type: :answer_display, display: "displayed")
      end
      wait_for("t1 settled with its display") { settled?("t1", %w[hi displayed]) }

      owner_turn("t2", reply: "never displayed", display_pending: true)
      @engine.event_log.notify(type: :turn_started, turn_id: "t3", prompt: "next")
      wait_for("t2 settled at t3's start") { settled?("t2", ["hi", "never displayed"]) }
    end

    it "settles a late answer display's turn when nothing was owed to it (attached after the turn's end)" do
      start_bridge(ToyAudience.registration)
      owner_turn("t1", reply: "plain", display_pending: true)
      # Attached after the end: the backfill holds the answer before its display.
      expect(get("snapshot").first).to eq(200)
      wait_for("t1 backfilled") { settled?("t1", %w[hi plain]) }
      @engine.event_log.synchronize do
        last = @session.messages.last.merge(content: "displayed")
        @session.messages = @session.messages[0...-1] + [last]
        @engine.event_log.notify(type: :answer_display, display: "displayed")
      end
      wait_for("t1 settled with its display") { settled?("t1", %w[hi displayed]) }
    end

    it "reads a wake turn from its note: the turn's items start where it opened" do
      wake = { role: "system", kind: "note", source: "context", content: "[CONTEXT NOTE from context, 10:00]\nx\n[END NOTE]",
               turn_start: true, turn_id: "t-wake" }
      start_bridge(ToyAudience.registration, messages: history(%w[t0 first one]) + [wake, { role: "assistant", content: "woke" }])
      wait_for("the wake turn backfilled") { get("turn", turn_id: "t-wake").first == 200 }
      expect(get("turn", turn_id: "t-wake").last["items"].map { |item| item["role"] }).to eq(%w[system assistant])
    end

    it "seeds the fold from the Bridge's turn state after the backfill, on the instance's thread, gated" do
      seen = Queue.new
      seed = lambda { |viewer, owner|
        seen << [viewer, Thread.current.name, owner.keys.sort]
        { status: "running", note: "seeded #{ToyAudience::SECRET}" }
      }
      fold = Class.new(ToyAudience::Fold) do
        def seed(value) = (@seeded = value)
        def state = super.merge(seeded: @seeded)
      end
      registration = ToyAudience.registration.with(seed: seed, fold: -> { fold.new })
      start_bridge(registration, messages: history(%w[t1 a b]))
      state = get("snapshot").last["state"]
      expect(state["seeded"]).to eq("status" => "running", "note" => "seeded [redacted]")
      expect(seen.pop).to eq(["v1", "audience:toy", %i[continue_offer current_turn pending_question queued]])
    end

    it "keeps a turn's streamed items when its end names no kept range" do
      start_bridge(ToyAudience.registration)
      get("snapshot")
      @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "p")
      @engine.event_log.notify(type: :turn_canceled, turn_id: "t1")
      wait_for("t1 streamed") { get("turn", turn_id: "t1").first == 200 }
      expect(get("turn", turn_id: "t1").last["items"].map { |item| item["type"] }).to eq(%w[turn_started turn_canceled])
    end

    it "never lets the owner's secret reach the snapshot or the turn sink, backfilled or settled" do
      start_bridge(ToyAudience.registration, messages: history(["t1", "old #{ToyAudience::SECRET}", "fine"]))
      get("snapshot")
      owner_turn("t2", prompt: "new #{ToyAudience::SECRET}", reply: "sk-ant-#{"a" * 24}")
      wait_for("t2 settled") { get("turn", turn_id: "t2").last.dig("items", 0, "content").to_s.start_with?("new") }

      bodies = [get("snapshot"), get("turn", turn_id: "t1"), get("turn", turn_id: "t2")].map { |_, body| JSON.generate(body) }
      bodies.each do |body|
        expect(body).not_to include(ToyAudience::SECRET)
        expect(body).not_to include("sk-ant-aaaa")
        expect(body).to include("[redacted]")
      end
    end
  end

  describe "the stream" do
    it "joins with a snapshot frame of the fold, then goes live in audience seqs" do
      start_bridge(ToyAudience.registration, messages: history(%w[t1 a b]))
      live = stream
      first = live.wait_frames(1).first
      expect(first.event).to eq("snapshot")
      expect(first.data.dig("snapshot", "items").map { |item| item["content"] }).to eq(%w[a b])
      expect(first.data.dig("session_state_snapshot", "status")).to eq("idle")

      @engine.event_log.notify(type: :toy_note, text: "x")
      note = live.wait_frames(2).last
      expect(note.data).to include("type" => "toy_note", "text" => "x", "event_seq" => first.data.dig("snapshot", "event_seq") + 1)
    end

    it "replays from a cursor of its epoch, and resets a cursor behind the ring" do
      start_bridge(ToyAudience.registration)
      epoch = get("snapshot").last["event_id"].split("-").last
      3.times { |i| @engine.event_log.notify(type: :toy_note, n: i) }
      wait_for("three notes") { get("snapshot").last["event_seq"] == 3 }

      replay = stream(cursor: "1-#{epoch}")
      expect(replay.wait_frames(2).map { |f| [f.id, f.data["n"]] }).to eq([["2-#{epoch}", 1], ["3-#{epoch}", 2]])

      300.times { |i| @engine.event_log.notify(type: :toy_note, n: i) }
      wait_for("the ring rolled over") { get("snapshot").last["event_seq"] == 303 }
      behind = stream(cursor: "1-#{epoch}")
      expect(behind.wait_frames(1).first.event).to eq("reset")
    end

    it "drops an owner event type it doesn't list: a new type leaves its output unchanged" do
      start_bridge(ToyAudience.registration)
      before = get("snapshot").last
      @engine.event_log.notify(type: :brand_new_owner_event, text: "x")
      @engine.event_log.notify(type: :toy_note, text: "after")
      wait_for("the note") { get("snapshot").last["event_seq"] == before["event_seq"] + 1 }
      expect(get("snapshot").last["items"].map { |item| item["type"] }).to eq(%w[toy_note])
    end

    it "keeps the owner's own stream byte-identical with a toy attached" do
      bytes = [true, false].map do |with_toy|
        bridge = with_toy ? start_bridge(ToyAudience.registration) : start_bridge
        bridge.audiences_tick
        owner_turn("t1", prompt: "p", reply: "r")
        @engine.event_log.notify(type: :toy_note, text: "z")
        owner = toy_client.stream("/session/#{@session.id}/stream")
        owner.wait_frames(4)
        # The heartbeats' count is the clock's.
        owner.raw.gsub(bridge.epoch, "EPOCH").gsub(": ping\r\n\r\n", "")
      end
      expect(bytes.first).to eq(bytes.last)
      expect(bytes.first).to include("id: 4-EPOCH")
    end
  end

  describe "poison" do
    it "starts a new epoch on a projector raise: open streams end, the old cursor resets" do
      boom = ->(event) { raise "toy failure" if event["text"] == "boom" }
      start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: boom) }),
                   messages: history(%w[t1 a b]))
      old = get("snapshot").last["event_id"]
      live = stream(cursor: old)
      @engine.event_log.notify(type: :toy_note, text: "boom")

      expect(live.wait_closed).to be(true)
      wait_for("a new epoch") { get("snapshot").last["event_id"].split("-").last != old.split("-").last }
      expect(get("snapshot").last["items"].map { |item| item["content"] }).to eq(%w[a b])
      again = stream(cursor: old)
      expect(again.wait_frames(1).first.event).to eq("reset")
    end

    it "starts a new epoch on a gap in its feed" do
      gate = Queue.new
      hold = ->(event) { gate.pop if event["text"] == "hold" }
      start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: hold) }), feed_capacity: 4)
      old = get("snapshot").last["event_id"]
      @engine.event_log.notify(type: :toy_note, text: "hold")
      10.times { |i| @engine.event_log.notify(type: :toy_note, n: i) }
      gate << true

      wait_for("a new epoch") { get("snapshot").last["event_id"].split("-").last != old.split("-").last }
    end

    it "leaves no stream open when the projector factory raises during a poisoning" do
      calls = 0
      boom = ->(event) { raise "toy failure" if event["text"] == "boom" }
      factory = lambda do
        calls += 1
        raise "toy factory down" if calls >= 2

        ToyAudience::Projector.new(on_event: boom)
      end
      bridge = start_bridge(ToyAudience.registration(projector: factory))
      live = stream
      live.wait_frames(1)
      expect(bridge.open_streams).to eq(1)

      @engine.event_log.notify(type: :toy_note, text: "boom")
      expect(live.wait_closed).to be(true)
      wait_for("the stream uncounted and the instance gone") { bridge.open_streams.zero? && audience_threads.empty? }
    end

    # A Continue's steps are a second range of the same turn id
    # (TurnRanges: "<id>~<from>"): settled live and backfilled after a
    # poisoning, the fold is the same.
    it "keys a Continue's turn as the backfill does, so a poisoning leaves the fold as it was" do
      boom = ->(event) { raise "toy failure" if event["text"] == "boom" }
      start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: boom) }),
                   messages: history(%w[t0 x y]))
      get("snapshot")
      owner_turn("t1", prompt: "a", reply: "b")
      owner_turn("t1", prompt: "c", reply: "d")
      wait_for("the Continue settled") { get("turn", turn_id: "t1~4").first == 200 }
      live = get("snapshot").last

      @engine.event_log.notify(type: :toy_note, text: "boom")
      wait_for("a new epoch") { get("snapshot").last["event_id"].split("-").last != live["event_id"].split("-").last }
      after = get("snapshot").last
      expect(after["items"]).to eq(live["items"])
      expect(after["items"].map { |item| item["content"] }).to eq(%w[x y a b c d])
    end

    it "cuts a projector call that hangs past its budget: the instance poisons, the owner's turn never waits" do
      hang = ->(event) { sleep 30 if event["text"] == "hang" } # sleep-ok: the hang the budget cuts
      bridge = start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: hang) }),
                            messages: history(%w[t1 a b]), call_budget: 0.2)
      old = get("snapshot").last["event_id"]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @engine.event_log.notify(type: :toy_note, text: "hang")
      owner_turn("t2", reply: "fine")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      wait_for("a new epoch") { get("snapshot").last["event_id"].split("-").last != old.split("-").last }
      expect(bridge.audiences.instance("toy", "v1")).not_to be_nil
    end

    it "never makes the worker's idle tick wait on an instance whose thread is inside a call" do
      stub_const("Samagotchi::Bridge::Audience::JOIN_SECONDS", 5.0)
      entered = Queue.new
      hang = lambda { |event|
        next unless event["text"] == "hang"

        entered << true
        sleep 30 # sleep-ok: the hang the budget cuts
      }
      active = true
      bridge = start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: hang) },
                                                     active: ->(_viewer) { active }), call_budget: 2.0)
      get("snapshot")
      @engine.event_log.notify(type: :toy_note, text: "hang")
      entered.pop
      active = false
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      bridge.audiences_tick
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      expect(bridge.audiences.instance("toy", "v1")).to be_nil
      # Its thread ends at the budget's cut (no thread left for the next example).
      wait_for("the cut thread to end", timeout: 5) { audience_threads.empty? }
    end

    it "detaches after three poisonings within a minute and stays unattachable for a while" do
      boom = ->(event) { raise "toy failure" if event["text"] == "boom" }
      bridge = start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: boom) }))
      get("snapshot")
      3.times do
        epoch = get("snapshot").last["event_id"]
        @engine.event_log.notify(type: :toy_note, text: "boom")
        wait_for("poisoned") { (s = get("snapshot")).first == 404 || s.last["event_id"].split("-").last != epoch.split("-").last }
      end
      wait_for("detached") { get("snapshot").first == 404 }
      expect(get("snapshot")).to eq([404, { "error" => "no_audience" }])
      bridge.audiences_tick
      expect(get("snapshot").first).to eq(404)
      expect(audience_threads).to be_empty
    end
  end

  describe "refusals" do
    before { start_bridge(ToyAudience.registration) }

    it "answers 404 no_audience, never a detail, for a missing, garbled or invalid viewer and an unknown audience" do
      [path("snapshot", viewer: nil), path("snapshot", viewer: ""), path("snapshot", viewer: "../x"),
       path("snapshot", name: "nope"), "#{path("snapshot")}&viewer=v2", "/session/#{@session.id}/audience/toy/snapshot?viewer=%zz",
       "/session/other/audience/toy/snapshot?viewer=v1", path("turn")].each do |p|
        expect(toy_client.get(p)).to eq([404, { "error" => "no_audience" }]), p
      end
    end

    it "refuses a plain-number or garbled cursor, by query or by header" do
      epoch = get("snapshot").last["event_id"].split("-").last
      ["3", "x", "3-", "-#{epoch}", "3-#{epoch}-1"].each do |cursor|
        expect(stream(cursor: cursor).refusal).to eq("error" => "no_audience"), cursor
        expect(toy_client.stream(path("stream"), headers: { "Last-Event-ID" => cursor }).refusal).to eq("error" => "no_audience")
      end
    end

    it "ignores ?raw=1" do
      live = stream(raw: "1")
      live.wait_frames(1)
      @engine.event_log.notify(type: :generation_chunk, iteration: 1, text: "t", payload: { "usage" => {} })
      expect(live.wait_frames(2).last.data).not_to have_key("payload")
    end

    it "answers an older Bridge's 404 not_found for the request today's routes don't take" do
      request = "GET /session/#{@session.id}/audience/toy/stream?viewer=v1"
      expect(@bridges.last.send(:route_for, "GET", request.split(" ").last.split("?").first)).to be_nil
      expect(Samagotchi::Bridge::AUDIENCE_PATH).to match(request.split(" ").last.split("?").first)
    end
  end

  describe "lifecycle" do
    it "detaches within a second of the viewer's revoke, mid-turn" do
      active = true
      bridge = start_bridge(ToyAudience.registration(active: ->(_viewer) { active }))
      bridge.audiences_tick
      live = stream
      live.wait_frames(1)
      @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "p")
      before = observers

      active = false
      expect(live.wait_closed(timeout: 1)).to be(true)
      wait_for("detached", timeout: 1) { observers == before - 1 && audience_threads.empty? }
      expect(get("snapshot")).to eq([404, { "error" => "no_audience" }])
    end

    it "counts a holds_worker stream as the owner's are counted, and none of another" do
      [true, false].each do |holds|
        bridge = start_bridge(ToyAudience.registration(holds_worker: holds))
        bridge.audiences_tick
        idle_since = bridge.last_client_activity_at
        live = stream
        live.wait_frames(1)
        expect([bridge.open_streams, bridge.streams_served]).to eq(holds ? [1, 1] : [0, 0])
        expect(bridge.last_client_activity_at > idle_since).to be(holds)
        live.stop
      end
    end

    it "lets an ask waiting on a slow backfill go at once when the Bridge stops" do
      slow = Class.new(ToyAudience::Projector) do
        def turn_items(messages)
          sleep(0.5) # sleep-ok: a slow backfill is the behaviour
          super
        end
      end
      bridge = start_bridge(ToyAudience.registration(projector: -> { slow.new }),
                            messages: history(%w[t1 a b], %w[t2 c d], %w[t3 e f], %w[t4 g h]))
      ask = Thread.new { get("snapshot") }
      wait_for("the backfill under way") { audience_threads.any? }
      stopping = Thread.new { bridge.stop }
      join!(stopping, "Bridge#stop (not the 2 s backfill)", timeout: 1.5)
      expect(join!(ask, "the waiting ask", timeout: 1.5).value.first).to eq(404).or be_nil
    end

    it "stops within the request grace with an audience stream open" do
      bridge = start_bridge(ToyAudience.registration)
      live = stream
      live.wait_frames(1)
      started = SpecWaiting.mono
      bridge.stop
      expect(SpecWaiting.mono - started).to be < Samagotchi::Bridge::REQUEST_GRACE_SECONDS + 1
      expect(live.wait_closed).to be(true)
      expect(audience_threads).to be_empty
    end

    it "never makes a turn wait on a slow audience client" do
      start_bridge(ToyAudience.registration)
      slow = TCPSocket.new("127.0.0.1", @port)
      slow.write("GET #{path("stream")} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Chi-Bridge: #{@secret}\r\n\r\n")
      wait_for("the slow stream opened") { @bridges.last.open_streams == 1 }
      text = "x" * 4000
      turn = Thread.new { 2000.times { @engine.event_log.notify(type: :generation_chunk, iteration: 1, text: text) } }
      join!(turn, "2000 owner events with a slow audience client")
    ensure
      slow&.close
    end

    it "leaves nothing behind when a factory raises at attach, and attaches the next time" do
      raised = false
      projector = lambda do
        next ToyAudience::Projector.new if raised

        raised = true
        raise "toy factory failure"
      end
      bridge = start_bridge(ToyAudience.registration(projector: projector))
      before = observers
      expect { bridge.audiences_tick }.not_to raise_error
      expect(observers).to eq(before)
      expect(audience_threads).to be_empty
      expect(get("snapshot").first).to eq(200)
      expect(observers).to eq(before + 1)
    end

    it "serves one shared copy to every viewer of an audience not per viewer, and keeps it when one viewer leaves" do
      active = { "v1" => true, "v2" => true }
      start_bridge(ToyAudience.registration(per_viewer: false, active: ->(viewer) { viewer.nil? || active[viewer] }))
      first = get("snapshot", viewer: "v1").last["event_id"]
      expect(get("snapshot", viewer: "v2").last["event_id"]).to eq(first)
      expect(audience_threads.size).to eq(1)

      active["v2"] = false
      expect(get("snapshot", viewer: "v2").first).to eq(404)
      expect(get("snapshot", viewer: "v1").last["event_id"]).to eq(first)
    end
  end
end
