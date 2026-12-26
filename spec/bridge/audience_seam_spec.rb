# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "support/worker_fixtures"
require "support/test_backend"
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

  before do
    @bridges = []
    @clients = []
    WebMock.allow_net_connect! if defined?(WebMock)
  end

  after do
    @clients.each(&:stop)
    @bridges.each(&:stop)
    # An instance that detached itself is joined by nobody: none is left for the next example.
    wait_for("the audience threads to end") { audience_threads.empty? }
  ensure
    WebMock.disable_net_connect! if defined?(WebMock)
  end

  # A Bridge on a real Engine whose session holds +messages+; the toy
  # registrations given. Returns the Bridge; @engine, @session, @port,
  # @secret name its parts.
  def start_bridge(*registrations, messages: [], poll_interval: 0.05, feed_capacity: nil, heartbeat_interval: 0.2)
    @engine = Samagotchi::Engine.new(client: client)
    @session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
    @session.messages = messages
    @engine.session = @session
    hold_worker(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir))
    audiences = Samagotchi::Bridge::Audiences.new(poll_interval: poll_interval, **(feed_capacity ? { feed_capacity: feed_capacity } : {}))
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

    it "adds none for a registered audience until an active viewer asks: the tick attaches nobody" do
      active = false
      bridge = start_bridge(ToyAudience.registration(active: ->(_viewer) { active }))
      before = observers
      bridge.audiences_tick
      expect(get("snapshot").first).to eq(404)
      expect(observers).to eq(before)
      expect(audience_threads).to be_empty
      expect(@sidecar["audiences"]).to eq("toy" => 1)

      active = true
      bridge.audiences_tick
      expect(observers).to eq(before)
      expect(audience_threads).to be_empty

      expect(get("snapshot").first).to eq(200)
      expect(observers).to eq(before + 1)
      expect(audience_threads.size).to eq(1)
      expect(audience_threads.first.priority).to eq(-3)
    end
  end

  describe "attach, backfill, settle" do
    it "yields between finished turns, including one skipped by the projector" do
      projector = Class.new(ToyAudience::Projector) do
        def turn_items(messages)
          return [] if messages.first[:content] == "skip"

          super
        end
      end
      turns = [%w[t1 first one], %w[t2 skip this], %w[t3 third three]]
      allow(Thread).to receive(:pass).and_call_original
      start_bridge(ToyAudience.registration(projector: -> { projector.new }), messages: history(*turns))

      status, snapshot = get("snapshot")

      expect(status).to eq(200)
      expect(snapshot["items"].map { |item| item["content"] }).to eq(%w[first one third three])
      expect(Thread).to have_received(:pass).at_least(turns.size).times
    end

    it "backfills the finished turns at attach and settles each turn at its end" do
      bridge = start_bridge(ToyAudience.registration, messages: history(%w[t1 first one]))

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

    it "skips a backfilled turn whose settle raises and keeps backfilling the remaining turns" do
      fold = Class.new(ToyAudience::Fold) do
        def settle(turn_id, items)
          raise "one bad old turn" if turn_id == "t1"

          super
        end
      end
      registration = ToyAudience.registration.with(fold: -> { fold.new })
      allow(Samagotchi::Degrade).to receive(:note).and_call_original
      start_bridge(registration, messages: history(%w[t1 first one], %w[t2 second two]))

      status, snapshot = get("snapshot")

      expect(status).to eq(200)
      expect(snapshot["items"].map { |item| item["content"] }).to eq(%w[second two])
      expect(Samagotchi::Degrade).to have_received(:note)
        .with(:bridge, "audience_settle_failed", kind_of(RuntimeError), audience: "toy").once
    end

    it "strikes out when a backfill failure escapes and refuses another attach" do
      backfills = 0
      allow_any_instance_of(Samagotchi::Bridge::Audience).to receive(:backfill).and_wrap_original do |original, *args, **kwargs|
        backfills += 1
        original.call(*args, **kwargs)
        raise "backfill escaped"
      end
      bridge = start_bridge(ToyAudience.registration, messages: history(%w[t1 first one]))
      get("snapshot")
      wait_for("the escaped backfill detaches") { bridge.audiences.instance("toy", "v1").nil? }

      expect(get("snapshot")).to eq([404, { "error" => "no_audience" }])
      expect(backfills).to eq(1)
    end

    it "attaches on an ask mid-turn: the running turn is settled at its end" do
      start_bridge(ToyAudience.registration)
      @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "running")

      expect(get("snapshot").first).to eq(200)
      end_turn("t1", prompt: "running", reply: "done")
      wait_for("t1 settled") { settled?("t1", %w[running done]) }
    end

    # LOW3: the ring slice a first attach mid-turn feeds is the running
    # turn's only: a ring whose last turn_started is another turn's (its
    # end never ringed) gives none, and the running turn streams blind.
    it "takes the ring slice only for the running turn: another turn's start, or no running turn, gives none" do
      bridge = start_bridge(ToyAudience.registration)
      accumulator = bridge.instance_variable_get(:@accumulator)
      log = @engine.event_log
      log.notify(type: :turn_started, turn_id: "t1", prompt: "running")
      log.notify(type: :generation_chunk, iteration: 1, text: "so far")
      expect(bridge.send(:audience_running_turn).map { |event| event[:type] }).to eq(%i[turn_started generation_chunk])

      allow(accumulator).to receive(:current_turn).and_raise("never copied under the owner's lock")
      allow(accumulator).to receive(:running_turn_id).and_return({ turn_id: "t2" })
      expect(bridge.send(:audience_running_turn)).to eq([])
      allow(accumulator).to receive(:running_turn_id).and_return(nil)
      expect(bridge.send(:audience_running_turn)).to eq([])
    end

    # The e2e flake of 2026-12-07 (lan.spec.js "joins mid-turn"): a first
    # read mid-turn answered between the backfill and the ring slice's
    # handling got a running turn with nothing of it yet at seq 0, then
    # its start again on the stream. The slice is handled before the
    # instance is ready: the first read holds the turn so far.
    it "answers a first read mid-turn with the running turn so far: the ring slice is handled before it is ready" do
      slow = ->(event) { sleep 0.3 if event["type"].to_s == "generation_chunk" } # sleep-ok: a slow projector
      start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: slow) }))
      log = @engine.event_log
      log.notify(type: :turn_started, turn_id: "t1", prompt: "running")
      # A whole line: core's text guard lets it go at once (a part line waits for its end).
      log.notify(type: :generation_chunk, iteration: 1, text: "so far\n")

      status, snap = get("snapshot")
      expect(status).to eq(200)
      expect(snap["event_seq"]).to eq(2)
      expect(snap["items"].map { |item| item["type"] }).to eq(%w[turn_started generation_chunk])
    end

    # The same for a turn that starts after the attach and before the seed
    # (no ring slice): what the feed holds at the seed goes in first too.
    it "answers a first read with a turn that started between the attach and the seed" do
      slow = ->(event) { sleep 0.3 if event["type"].to_s == "turn_started" } # sleep-ok: a slow projector
      seed = lambda { |_viewer, _owner|
        @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "late")
        { status: "running" }
      }
      fold = Class.new(ToyAudience::Fold) { def seed(_value) = nil }
      registration = ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: slow) })
      start_bridge(registration.with(seed: seed, fold: -> { fold.new }))

      status, snap = get("snapshot")
      expect(status).to eq(200)
      expect(snap["event_seq"]).to eq(1)
      expect(snap["items"].map { |item| item["type"] }).to eq(%w[turn_started])
    end

    it "takes the ring slice of a running turn without a turn id (an older start)" do
      bridge = start_bridge(ToyAudience.registration)
      @engine.event_log.notify(type: :turn_started, prompt: "unnamed")
      expect(bridge.send(:audience_running_turn).map { |event| event[:type] }).to eq(%i[turn_started])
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

    it "degrades projector and fold seed failures without failing the attach" do
      projector = Class.new(ToyAudience::Projector) do
        def seed(_value) = raise("projector seed failed")
      end
      fold = Class.new(ToyAudience::Fold) do
        def seed(_value) = raise("fold seed failed")
      end
      registration = ToyAudience.registration(projector: -> { projector.new })
                                  .with(seed: ->(*) { { status: "idle" } }, fold: -> { fold.new })
      allow(Samagotchi::Degrade).to receive(:note).and_call_original
      start_bridge(registration)

      expect(get("snapshot").first).to eq(200)
      expect(Samagotchi::Degrade).to have_received(:note)
        .with(:bridge, "audience_projector_seed_failed", kind_of(RuntimeError), audience: "toy").once
      expect(Samagotchi::Degrade).to have_received(:note)
        .with(:bridge, "audience_fold_seed_failed", kind_of(RuntimeError), audience: "toy").once
    end

    it "keeps a turn's streamed items when its end names no kept range" do
      start_bridge(ToyAudience.registration)
      get("snapshot")
      @engine.event_log.notify(type: :turn_started, turn_id: "t1", prompt: "p")
      @engine.event_log.notify(type: :turn_canceled, turn_id: "t1")
      status = nil
      types = nil
      wait_for("t1 canceled", seen: -> { [status, types] }) do
        status, body = get("turn", turn_id: "t1")
        types = body["items"]&.map { |item| item["type"] }
        status == 200 && types == %w[turn_started turn_canceled]
      end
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

  # +persist+: the fold's finished items handed over after each complete
  # backfill and each settle, on the instance's thread, outside its log's
  # lock; a failure there is one log line, never a poison.
  describe "persist" do
    def persisting(sink = Queue.new)
      @persisted = sink
      ->(viewer, items, _drawings) { sink << [viewer, items.map { |item| item[:content] || item[:type] }, Thread.current.name] }
    end

    def persisted_until(contents)
      seen = []
      wait_for("persisted #{contents.inspect}", seen: -> { seen.last }) do
        seen << @persisted.pop until @persisted.empty?
        seen.last&.[](1) == contents
      end
      seen
    end

    it "rejects a persist that is neither false nor callable" do
      expect { ToyAudience.registration(persist: :turns) }.to raise_error(ArgumentError, /persist/)
      expect(ToyAudience.registration(persist: nil).persist).to be(false)
      expect(ToyAudience.registration(persist: persisting).persist).to respond_to(:call)
    end

    it "hands over the backfilled items, then each settled turn, the kept-streamed one included, on the instance's thread" do
      start_bridge(ToyAudience.registration(persist: persisting), messages: history(%w[t1 first one]))
      get("snapshot")
      expect(persisted_until(%w[first one]).last).to eq(["v1", %w[first one], "audience:toy"])

      owner_turn("t2", prompt: "second", reply: "two")
      persisted_until(%w[first one second two])

      # No kept range: the streamed items stay, and are handed over still.
      @engine.event_log.notify(type: :turn_started, turn_id: "t3", prompt: "p")
      @engine.event_log.notify(type: :turn_canceled, turn_id: "t3")
      persisted_until(%w[first one second two turn_started turn_canceled])
    end

    it "hands over a rolled-back turn's absence at the next settle" do
      fold = Class.new(ToyAudience::Fold) do
        def retain(ids)
          gone = @turns.keys - ids
          gone.each { |id| @turns.delete(id) }
          gone
        end
      end
      start_bridge(ToyAudience.registration(persist: persisting).with(fold: -> { fold.new }), messages: history(%w[t1 first one]))
      get("snapshot")
      persisted_until(%w[first one])
      @engine.event_log.synchronize { @session.messages = [] } # the owner's rollback
      owner_turn("t2", prompt: "second", reply: "two")
      expect(persisted_until(%w[second two]).last.first).to eq("v1")
    end

    it "hands over nothing from a backfill cut short by a detach" do
      slow = Class.new(ToyAudience::Projector) do
        def turn_items(messages)
          sleep(0.3) # sleep-ok: a slow backfill is the behaviour
          super
        end
      end
      bridge = start_bridge(ToyAudience.registration(projector: -> { slow.new }, persist: persisting),
                            messages: history(%w[t1 a b], %w[t2 c d], %w[t3 e f], %w[t4 g h]))
      ask = Thread.new { get("snapshot") }
      wait_for("the backfill under way") { audience_threads.any? }
      join!(Thread.new { bridge.stop }, "Bridge#stop", timeout: 1.5)
      join!(ask, "the waiting ask", timeout: 1.5)
      sleep 0.4 # sleep-ok: the cut-short backfill's thread would hand over now
      expect(@persisted).to be_empty
    end

    it "logs a raising persist once, keeps the stream, ring and owner's bytes, and never poisons" do
      want = begin
        start_bridge
        owner_turn("t1", prompt: "p", reply: "r")
        owner = toy_client.stream("/session/#{@session.id}/stream")
        owner.wait_frames(3)
        owner.raw.gsub(@bridges.last.epoch, "EPOCH").gsub(": ping\r\n\r\n", "")
      ensure
        @clients.each(&:stop)
        @bridges.each(&:stop)
        @clients.clear
        @bridges.clear
      end

      calls = Queue.new
      failing = lambda { |_viewer, _items, _drawings|
        calls << true
        raise Errno::ENOSPC, "view.json"
      }
      allow(Samagotchi::Degrade).to receive(:note).and_call_original
      bridge = start_bridge(ToyAudience.registration(persist: failing))
      first = get("snapshot").last
      wait_for("the backfill's persist") { calls.size >= 1 }
      live = stream(cursor: first["event_id"])
      owner_turn("t1", prompt: "p", reply: "r")
      frames = live.wait_frames(4)
      expect(frames.map(&:event)).to eq(%w[turn_started generation_chunk turn_completed turn_settled])
      wait_for("persist called twice") { calls.size >= 2 }
      snap = get("snapshot").last
      expect(snap["event_id"].split("-").last).to eq(first["event_id"].split("-").last)
      expect(snap["items"].map { |item| item["content"] }).to eq(%w[p r])
      expect(stream(cursor: first["event_id"]).wait_frames(4).map(&:event)).to eq(frames.map(&:event))
      expect(live.closed?).to be(false)
      expect(Samagotchi::Degrade).to have_received(:note)
        .with(:bridge, "audience_persist_failed", kind_of(Errno::ENOSPC), audience: "toy").twice
      expect(Samagotchi::Degrade).not_to have_received(:note).with(:bridge, "audience_poisoned", any_args)
      owner = toy_client.stream("/session/#{@session.id}/stream")
      owner.wait_frames(3)
      expect(owner.raw.gsub(bridge.epoch, "EPOCH").gsub(": ping\r\n\r\n", "")).to eq(want)
    end

    it "delays only the audience when a persist is slow: the owner's turn and stream go on" do
      # A stuck disk (10 s), let go at the end so no thread outlives the example.
      release = Queue.new
      slow = ->(_viewer, _items, _drawings) { release.pop(timeout: 10) }
      start_bridge(ToyAudience.registration(persist: slow))
      expect(get("snapshot").first).to eq(200) # ready before the backfill's persist ends
      owner = toy_client.stream("/session/#{@session.id}/stream?from_seq=0")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      owner_turn("t1", prompt: "p", reply: "r")
      owner_turn("t2", prompt: "q", reply: "s")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(2, below: 10) # not the 10 s hang
      wait_for("the owner's stream has both turns", seen: -> { owner.frames.map(&:event) }) do
        owner.frames.count { |frame| frame.event == "turn_completed" } == 2
      end
    ensure
      release&.close
    end
  end

  # A projector's optional #turn_drawing(messages, range, items): each
  # finished turn's drawing, gated, kept by the fold beside its items
  # (#settle(key, items, drawing:)), answered by the snapshot (+drawings+,
  # the fold's #drawings) and handed to +persist+; a failure there draws
  # nothing for that turn, never a poison. Without it nothing changes.
  describe "drawings" do
    let(:drawing_projector) do
      Class.new(ToyAudience::Projector) do
        attr_accessor :fail_on

        def turn_drawing(messages, range, items)
          raise "boom" if fail_on && fail_on == range.id

          { range.id => { events: [{ type: "turn_started", prompt: items.first[:content] }],
                          end: { type: "turn_completed", note: "#{ToyAudience::SECRET} #{messages.size}" } } }
        end
      end
    end
    let(:drawing_fold) do
      Class.new(ToyAudience::Fold) do
        def settle(turn_id, items, drawing: nil)
          super(turn_id, items)
          (@drawings ||= {})[turn_id] = drawing
        end

        def drawings = (@drawings || {}).values.compact.reduce({}, :merge)
      end
    end

    def drawing_registration(projector, persist: false)
      fold = drawing_fold
      ToyAudience.registration(projector: -> { projector }, persist: persist).with(fold: -> { fold.new })
    end

    it "answers each finished turn's drawing in the snapshot, gated, from the backfill and each settle" do
      projector = drawing_projector.new
      start_bridge(drawing_registration(projector), messages: history(%w[t1 first one]))
      expect(get("snapshot").last["drawings"]).to eq(
        "t1" => { "events" => [{ "type" => "turn_started", "prompt" => "first" }],
                  "end" => { "type" => "turn_completed", "note" => "[redacted] 2" } }
      )
      owner_turn("t2", prompt: "second", reply: "two")
      wait_for("t2's drawing") { get("snapshot").last["drawings"]&.key?("t2") }
      expect(get("snapshot").last.dig("drawings", "t2", "end", "note")).to eq("[redacted] 4")
    end

    it "hands the drawings to persist beside the items" do
      sink = Queue.new
      persist = ->(viewer, items, drawings) { sink << [viewer, items.size, drawings.keys] }
      start_bridge(drawing_registration(drawing_projector.new, persist: persist), messages: history(%w[t1 first one]))
      get("snapshot")
      expect(sink.pop(timeout: 3)).to eq(["v1", 2, ["t1"]])
      owner_turn("t2", prompt: "second", reply: "two")
      seen = []
      wait_for("t2 persisted", seen: -> { seen.last }) do
        seen << sink.pop until sink.empty?
        seen.last == ["v1", 4, %w[t1 t2]]
      end
    end

    it "draws nothing for a turn whose drawing raises: its items stay, no poison, one degrade line" do
      projector = drawing_projector.new
      projector.fail_on = "t2"
      allow(Samagotchi::Degrade).to receive(:note).and_call_original
      start_bridge(drawing_registration(projector), messages: history(%w[t1 first one]))
      epoch = get("snapshot").last["event_id"].split("-").last
      owner_turn("t2", prompt: "second", reply: "two")
      wait_for("t2 settled") { settled?("t2", %w[second two]) }
      snap = get("snapshot").last
      expect(snap["drawings"].keys).to eq(["t1"])
      expect(snap["event_id"].split("-").last).to eq(epoch)
      expect(Samagotchi::Degrade).to have_received(:note).with(:bridge, "audience_turn_drawing_failed", kind_of(RuntimeError), audience: "toy").once
      expect(Samagotchi::Degrade).not_to have_received(:note).with(:bridge, "audience_poisoned", any_args)
    end

    # Core's never-list wraps whatever projector is registered: one that
    # puts the owner's cost, model and tool arguments into its events, items
    # and drawings gets none of them to the stream, the snapshot, the turn
    # sink or the view on disk (persist).
    it "takes the owner-only fields a projector emits out of its events, items, drawings and the view it persists" do
      leaky = Class.new(drawing_projector) do
        def event(event) = super.map { |out| out.merge(cost_usd: 0.42, model: "OWNER-MODEL") }

        def turn_items(messages) = super.map { |item| item.merge(arguments: { "cmd" => "OWNER-ARGS" }) }

        def turn_drawing(messages, range, items)
          super.transform_values { |turn| turn.merge(total_tokens: { "input" => 77_777 }, events: turn[:events].map { |e| e.merge(thinking: "OWNER-THOUGHT") }) }
        end
      end
      sink = Queue.new
      persist = ->(_viewer, items, drawings) { sink << JSON.generate([items, drawings]) }
      start_bridge(drawing_registration(leaky.new, persist: persist), messages: history(%w[t1 first one]))
      live = stream
      live.wait_frames(1)
      owner_turn("t2", prompt: "second", reply: "two\n")
      live.wait_frames(5)
      wait_for("t2's drawing") { get("snapshot").last["drawings"]&.key?("t2") }
      persisted = []
      wait_for("t2 persisted") do
        persisted << sink.pop until sink.empty?
        persisted.last.to_s.include?("second")
      end
      bodies = [live.raw, JSON.generate(get("snapshot").last), JSON.generate(get("turn", turn_id: "t2").last), *persisted]
      bodies.each do |body|
        expect(body).not_to include("OWNER-MODEL", "0.42", "OWNER-ARGS", "77777", "OWNER-THOUGHT")
        expect(body).not_to match(/"(cost_usd|model|arguments|total_tokens|thinking)"/)
      end
      expect(get("snapshot").last.dig("drawings", "t2", "events")).to eq([{ "type" => "turn_started", "prompt" => "second" }])
    end

    it "keeps the snapshot as it was for an audience that draws nothing: no drawings key, persist gets {}" do
      sink = Queue.new
      start_bridge(ToyAudience.registration(persist: ->(_viewer, _items, drawings) { sink << drawings }),
                   messages: history(%w[t1 first one]))
      expect(get("snapshot").last).not_to have_key("drawings")
      expect(sink.pop(timeout: 3)).to eq({})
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

    # Core's text guard wraps whatever projector is registered: the toy's
    # passes every chunk on as it is, and still the stream, the turn sink
    # and the snapshot get no private key block split over its texts.
    it "streams and settles no private key block the projector passed on, split over chunks and messages" do
      start_bridge(ToyAudience.registration)
      live = stream
      live.wait_frames(1)
      log = @engine.event_log
      log.notify(type: :turn_started, turn_id: "t1", prompt: "key?")
      log.notify(type: :generation_chunk, iteration: 1, text: "Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Bl")
      log.notify(type: :generation_chunk, iteration: 1, text: "bnNz\n-----END OPENSSH PRIVATE KEY-----\nafter\n")
      log.synchronize do
        from = @session.messages.size
        @session.messages = @session.messages + [{ role: "user", content: "key?", turn_id: "t1" },
                                                 { role: "assistant", content: "Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Bl" },
                                                 { role: "assistant", content: "bnNz\n-----END OPENSSH PRIVATE KEY-----\nafter" }]
        log.notify(type: :turn_completed, turn_id: "t1", kept_from: from, kept_to: @session.messages.size)
      end
      frames = live.wait_frames(6)
      expect(frames.map(&:event)).to eq(%w[snapshot turn_started generation_chunk generation_chunk turn_completed turn_settled])
      expect(frames.select { |f| f.event == "generation_chunk" }.sum("") { |f| f.data["text"] }).to eq("Here:\n[redacted]\nafter\n")
      wait_for("t1 settled") { settled?("t1", ["key?", "Here:\n[redacted]\n", "after"]) }
      bodies = [live.raw, JSON.generate(get("snapshot").last), JSON.generate(get("turn", turn_id: "t1").last)]
      bodies.each { |body| expect(body).not_to include("b3Bl", "bnNz") }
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
        expect(get("snapshot").first).to eq(with_toy ? 200 : 404) # the toy attached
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

  # Core's input filter (Registration#filter, AudiencePipeline): the
  # projector is given only what it passed of the owner's events, a turn's
  # messages and the turn state; the text guard still sees the owner's
  # boundaries of the events it drops.
  describe "the input filter" do
    let(:filter_class) do
      Class.new do
        def event(event) = event["type"] == "toy_secret" ? nil : event.except("owner_field")

        def turn_items(messages) = messages.reject { |m| (m[:role] || m["role"]).to_s == "system" }

        def turn_drawing(messages, _range, _items) = messages

        def seed(owner) = { status: owner.is_a?(Hash) && owner[:current_turn] ? "running" : "idle" }
      end
    end

    it "gives the projector only the events, turn messages and seed it passed" do
      projector = ToyAudience::Projector.new
      seeded = []
      filter = filter_class.new
      registration = ToyAudience.registration(projector: -> { projector })
                                .with(filter: ->(_viewer) { filter }, seed: ->(_viewer, value) { seeded << value and value })
      start_bridge(registration, messages: [{ role: "system", content: "OWNER-SYSTEM" }, *history(%w[t1 first one])])
      expect(get("snapshot").last["items"].map { |item| item["content"] }).to eq(%w[first one])
      expect(seeded).to eq([{ status: "idle" }])
      @engine.event_log.notify(type: :toy_secret, text: "OWNER-ONLY")
      @engine.event_log.notify(type: :toy_note, text: "shown", owner_field: "OWNER-FIELD")
      wait_for("the note") { projector.seen.any? { |event| event["type"] == "toy_note" } }
      expect(JSON.generate(projector.seen)).not_to include("OWNER-ONLY", "OWNER-FIELD")
    end

    it "flushes a held line at an owner boundary the filter drops" do
      dropping = Class.new(filter_class) do
        def event(event) = event["type"] == "tool_call_started" ? nil : super
      end
      start_bridge(ToyAudience.registration.with(filter: ->(_viewer) { dropping.new }))
      live = stream
      live.wait_frames(1)
      @engine.event_log.notify(type: :turn_started, turn_id: "t1")
      @engine.event_log.notify(type: :generation_chunk, iteration: 1, text: "Let me look")
      @engine.event_log.notify(type: :tool_call_started, iteration: 1, call_index: 0)
      frames = live.wait_frames(3)
      expect(frames.last.data).to include("type" => "generation_chunk", "text" => "Let me look")
    end
  end

  describe "poison" do
    it "resets an open stream after a swap and reads the new fold" do
      bridge = start_bridge(ToyAudience.registration, messages: history(%w[t1 a b]))
      old = get("snapshot").last["event_id"]
      live = stream(cursor: old)
      fold = Class.new(ToyAudience::Fold) do
        def items = super + [{ role: "assistant", content: "new fold" }]
      end
      registration = ToyAudience.registration.with(fold: -> { fold.new })
      expect(bridge.audiences.swap(["toy"], [registration])).to eq(1)
      expect(live.wait_closed).to be(true)
      again = stream(cursor: old)
      frame = again.wait_frames(1).first
      expect(frame.event).to eq("reset")
      expect(get("snapshot").last["items"].last["content"]).to eq("new fold")
    end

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

    it "never makes the worker's idle tick wait on an instance whose thread is inside a slow call" do
      stub_const("Samagotchi::Bridge::Audience::JOIN_SECONDS", 5.0)
      entered = Queue.new
      release = Queue.new
      slow = lambda { |event|
        next unless event["text"] == "hang"

        entered << true
        release.pop
      }
      active = true
      bridge = start_bridge(ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: slow) },
                                                     active: ->(_viewer) { active }))
      get("snapshot")
      @engine.event_log.notify(type: :toy_note, text: "hang")
      entered.pop
      active = false
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      bridge.audiences_tick
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      expect(bridge.audiences.instance("toy", "v1")).to be_nil
      # Its thread ends once the call returns (no thread left for the next example).
      release << true
      wait_for("the slow thread to end") { audience_threads.empty? }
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
      # It struck itself out on its own thread, which may still be on its way out.
      wait_for("the struck out thread to end") { audience_threads.empty? }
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

    it "refuses a snapshot and a stream without the Bridge's secret, or with another one" do
      ["", "0" * 64].each do |secret|
        client = ToyAudience::Client.new(@port, secret).tap { |c| @clients << c }
        status, body = client.get(path("snapshot"))
        expect([status, body["error"]]).to eq([403, "bridge_secret"]), "snapshot with #{secret.inspect}"
        expect(client.stream(path("stream")).status).to eq(403), "stream with #{secret.inspect}"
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
      # From a turn's start: core's text guard withholds a chunk it can't
      # place, and holds a line to its end.
      @engine.event_log.notify(type: :turn_started, turn_id: "t1")
      @engine.event_log.notify(type: :generation_chunk, iteration: 1, text: "t\n", payload: { "usage" => {} })
      expect(live.wait_frames(3).last.data).to include("type" => "generation_chunk").and(satisfy { |data| !data.key?("payload") })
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
      start_bridge(ToyAudience.registration(active: ->(_viewer) { active }))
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
      # Its thread may see the stop first and detach itself: then #stop doesn't join it.
      wait_for("the instance's thread to end") { audience_threads.empty? }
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
      start_bridge(ToyAudience.registration(projector: projector))
      before = observers
      expect(get("snapshot")).to eq([404, { "error" => "no_audience" }])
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
