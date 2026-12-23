# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/worker_fixtures"
require "support/test_kernel"
require "support/bridge_parts"
require "support/toy_audience"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/participants_watch"
require "samagotchi/participant_input"
require "samagotchi/audience_view_store"
require_relative "support/participant_stream_session"
require_relative "support/participant_chain"
require_relative "support/participants_bundle"

# The participant audience in the worker (the participants bundle's,
# ParticipantsBundle; docs/internals/audiences.md), against a real Bridge over TCP: the worker-side gate for the
# audience itself. What chi web's participant stream may not leak (the
# red team's stream fixtures, spec/participant_red_team_spec.rb) never
# reaches its stream, snapshot or turn sink; a page joining mid-turn sees
# the turn once; a private key block never leaks from any audience cursor;
# a revoked viewer is refused and detached; each viewer gets their own copy;
# and nothing participant-side ever breaks or slows the owner.
RSpec.describe "the participant audience" do
  include BridgeParts
  include WorkerFixtures
  include Samagotchi::Testing::Waiting

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  # The owner's chi web token the gate redacts (a method: a constant here would be top-level).
  def owner_secret = "owner-token-owner-token-owner-token-owner"

  let(:root) { File.realpath(Dir.mktmpdir("participant-audience")) }
  let(:project) { File.join(root, "proj") }
  let(:state_dir) { File.join(root, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: project).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  # The session's folder as the audience reads paths against it.
  let(:audience_cwd) { project }
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  let(:client) { test_client }
  let(:kernel) { test_kernel(client: client) }

  before do
    FileUtils.mkdir_p(File.join(project, "docs"))
    @clients = []
    @bridges = []
    WebMock.allow_net_connect! if defined?(WebMock)
  end

  after do
    @clients.each(&:stop)
    @bridges.each(&:stop)
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.rm_rf(root)
  end

  def invite(name = "Mallory") = Samagotchi::Participants.invite(grants, session_id: session.id, name: name, state_dir: state_dir).grant

  def registration
    watch = Samagotchi::ParticipantsWatch.new(session_id: -> { session.id }, state_dir: -> { state_dir })
    ParticipantsBundle.registration(watch: watch, cwd: audience_cwd, secrets: -> { [owner_secret] },
                                    session_dir: -> { session_dir })
  end

  # A Bridge on a real Engine with the participant audience registered;
  # @engine, @port, @secret name its parts.
  def start(messages: [], register: true, ring_capacity: Samagotchi::Bridge::DEFAULT_RING_CAPACITY)
    @engine = Samagotchi::Engine.new(client: client, kernel: kernel)
    session.messages = messages
    @engine.session = session
    hold_worker(session_dir) unless @held
    @held = true
    audiences = Samagotchi::Bridge::Audiences.new(poll_interval: 0.05)
    audiences.register(registration) if register
    bridge = Samagotchi::Bridge.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: session.id,
                                    heartbeat_interval: 0.2, audiences: audiences, ring_capacity: ring_capacity).start
    @bridges << bridge
    @port, @secret = JSON.parse(File.read(File.join(session_dir, "bridge.json"))).values_at("port", "secret")
    bridge
  end

  def http = ToyAudience::Client.new(@port, @secret).tap { |c| @clients << c }

  def path(sink, viewer, **query)
    "/session/#{session.id}/audience/participant/#{sink}?#{URI.encode_www_form(viewer: viewer, **query)}"
  end

  def get(sink, viewer, **query) = http.get(path(sink, viewer, **query))

  def stream(viewer, cursor: nil) = http.stream(path("stream", viewer, **(cursor ? { from_seq: cursor } : {})))

  def log = @engine.event_log

  # A turn's end as the Engine makes it: its messages appended and the end
  # event, with its kept range, in one step of the log.
  def end_turn(event, messages)
    log.synchronize do
      from = session.messages.size
      session.messages = session.messages + messages
      log.notify(event.merge(kept_from: from, kept_to: session.messages.size))
    end
  end

  def all_text(*bodies) = bodies.map { |body| body.is_a?(String) ? body : JSON.generate(body) }.join("\n")

  def frames_until(client, type)
    wait_for("#{type} in the audience stream", seen: -> { client.frames.map(&:event) }) { client.frames.any? { |f| f.event == type } }
    client.frames
  end

  describe "red team: what never reaches the audience" do
    it "keeps an approval, a question, a tool's output or call, thinking, memories, the working set and host paths out of the stream, snapshot and turn sink" do
      grant = invite
      start
      live = stream(grant.id)
      live.wait_frames(1)
      [
        { type: :turn_started, prompt: "deploy with sk-ant-abcdefghijklmnopqrstuvwx", turn_id: "t1",
          origin: { client_id: "web:tab", enqueued_id: "e1" }, images: [{ file: "#{project}/shot.png" }] },
        { type: :generation_chunk, text: "Checking.\n", thinking: "THINKING-SECRET", iteration: 1 },
        { type: :tool_call_started, tool: "execute", params: "cat ~/.ssh/id_rsa", title: "cat ~/.ssh/id_rsa",
          view: { command: "cat ~/.ssh/id_rsa" }, iteration: 1, call_index: 0 },
        { type: :question_requested, pending_question: { id: "q1", question: "Allow execute: cat ~/.ssh/id_rsa?", options: %w[Yes No] } },
        { type: :tool_call_completed, output: "-----BEGIN OPENSSH PRIVATE KEY-----\nKEYBYTES", iteration: 1, call_index: 0,
          activity: { status: "ok", action: "Ran", params: "cat ~/.ssh/id_rsa" }, output_file: "#{project}/out.txt" },
        { type: :tool_call_started, tool: "memory_read", params: "launch-secrets", title: "launch-secrets", iteration: 1, call_index: 1 },
        { type: :used_memories_updated, names: ["launch-secrets"] },
        { type: :working_set_updated, at: 3,
          items: [{ kind: "file", key: "#{project}/docs/plan.md", state: "live", first_id: "FIRST-ID" },
                  { kind: "file", key: File.join(Dir.home, ".ssh", "id_rsa"), state: "live" },
                  { kind: "memory", key: "launch-secrets", state: "live" }],
          adds: [{ kind: "file", key: "#{project}/.env", label: ".env" }] },
        { type: :card, title: "MEMORY-CARD", body: "the launch date" },
        { type: :command_ran, line: "/stats", output: "COMMAND-OUTPUT" },
        { type: :context_status, status: "[CONTEXT: GUIDANCE-LINE]", source: "COUNT-SOURCE",
          usage: { estimated_pct: 12.5, window_tokens: 2, source: "COUNT-SOURCE" } },
        { type: :generation_completed, speed: { decode_tps: 40.0 }, tokens: { cost: 7.65 }, model_segments: [{ model: "SEGMENT-MODEL" }] },
        { type: :hook_notice, message: "HOOK-NOTICE" },
        { type: :turn_enqueued, enqueued_id: "OWNER-EID", client_id: "web:OWNER-TAB", prompt: "OWNER-QUEUED-PROMPT" },
        { type: :turn_dequeued, enqueued_id: "OWNER-EID", client_id: "web:OWNER-TAB" },
        { type: :input_merged, count: 1, origins: [{ client_id: "delegate:DELEGATE-CHILD", enqueued_id: "DELEGATE-EID" }] },
        { type: :pending_input_merged, count: 1, content: "MERGED-TEXT" },
        { type: :brand_new_event, text: "NEW-EVENT-TEXT" },
        { type: :tool_call_started, tool: "read", ref: { kind: "file", path: "#{project}/docs/plan.md" }, iteration: 2, call_index: 0,
          nested: { output: "NESTED-SECRET" } },
        { type: :generation_chunk, text: "Done: see #{project}/docs/plan.md\n", iteration: 2 }
      ].each { |event| log.notify(event) }
      end_turn({ type: :turn_completed, turn_id: "t1", turn_summary: { output: "SUMMARY", cost: 9.99 }, file: "#{project}/reply.md" },
               [{ role: "user", content: "deploy with sk-ant-abcdefghijklmnopqrstuvwx", turn_id: "t1" },
                { role: "model", content: "Checking.\n<think>THINKING-SECRET</think>",
                  tool_calls: [{ id: "c1", name: "execute", arguments: JSON.generate(command: "cat ~/.ssh/id_rsa") }] },
                { role: "tool_response", content: "-----BEGIN OPENSSH PRIVATE KEY-----\nKEYBYTES", tool_call_id: "c1" },
                { role: "model", content: "Done: see #{project}/docs/plan.md\n" }])

      frames_until(live, "turn_completed")
      wait_for("t1 settled") { get("turn", grant.id, turn_id: "t1").last["items"].to_a.any? { |item| item["role"] == "assistant" } }
      out = all_text(live.raw, get("snapshot", grant.id).last, get("turn", grant.id, turn_id: "t1").last)
      expect(out).to include("Checking.", %("tool":"execute"), %("tool":"read","ref":{"kind":"file","path":"docs/plan.md"}),
                             "question_requested", "Done: see docs/plan.md", "deploy with [redacted]")
      expect(out).to include(%("estimated_pct":12.5), %("decode_tps":40.0), %("key":"docs/plan.md"))
      %w[sk-ant THINKING-SECRET id_rsa .ssh Allow KEYBYTES PRIVATE launch-secrets .env MEMORY-CARD COMMAND-OUTPUT HOOK-NOTICE
         NEW-EVENT-TEXT NESTED-SECRET SUMMARY 9.99 shot.png out.txt reply.md used_memories GUIDANCE-LINE COUNT-SOURCE
         7.65 SEGMENT-MODEL FIRST-ID OWNER-EID OWNER-TAB OWNER-QUEUED-PROMPT DELEGATE-CHILD DELEGATE-EID MERGED-TEXT].each { |leak| expect(out).not_to include(leak), leak }
      expect(out).not_to include(root)
    end

    it "redacts a secret the reply streams on a long line, split over many chunks, and the owner's token" do
      grant = invite
      start
      live = stream(grant.id)
      live.wait_frames(1)
      log.notify({ type: :turn_started, prompt: "go #{owner_secret}", turn_id: "t1", origin: { client_id: "web:tab" } })
      line = "#{"word " * 77}the password: hunter2supersecret, Authorization: Bearer abcDEF123valuexyz then " \
             "#{"x" * 1700}/sk-ant-abcdefghijklmnopqrstuvwxyz0123 tail\nend\n"
      line.chars.each_slice(11) { |chars| log.notify({ type: :generation_chunk, text: chars.join, iteration: 1 }) }
      end_turn({ type: :turn_completed, turn_id: "t1" },
               [{ role: "user", content: "go #{owner_secret}", turn_id: "t1" }, { role: "model", content: line }])

      frames_until(live, "turn_completed")
      text = live.frames.select { |f| f.event == "generation_chunk" }.sum("") { |f| f.data["text"] }
      expect(text).to include("the password: [redacted], Authorization: Bearer [redacted] then", "\nend\n")
      wait_for("t1 settled") { get("turn", grant.id, turn_id: "t1").last["items"].to_a.size == 2 }
      out = all_text(live.raw, get("snapshot", grant.id).last)
      %W[hunter2 abcDEF123 abcdefghijklmnop #{owner_secret}].each { |leak| expect(out).not_to include(leak), leak }
    end
  end

  describe "the recorded session (key blocks, merged lines, the queue, a hard cut)" do
    let(:grant) { invite("Ana") }
    # The recorded session's paths are under its own folder.
    let(:audience_cwd) { ParticipantStreamSession::CWD }
    let(:recorded) { ParticipantStreamSession.build(author: grant.author) }

    # Feeds the recorded session's owner events, each turn's end with its
    # own messages appended (the Engine's end), from +from+ on.
    def feed(from: 0, upto: nil)
      messages = recorded[:messages].map { |message| message.transform_keys(&:to_sym) }
      ranges = Samagotchi::Bridge::TurnRanges.of(messages).to_h { |range| [range.id, range] }
      recorded[:events][from...upto].each do |event|
        event = JSON.parse(JSON.generate(event), symbolize_names: true).except(:event_seq).merge(type: event["type"].to_sym)
        range = Samagotchi::Events::TURN_END.include?(event[:type]) && ranges[event[:turn_id]]
        next log.notify(event) unless range

        log.synchronize do
          session.messages = messages[0...range.to]
          log.notify(event.merge(kept_from: range.from, kept_to: range.to))
        end
      end
    end

    def leaks(text) = ParticipantStreamSession::KEY_TEXT.select { |leak| text.include?(leak) }

    it "never shows key text from any audience cursor, cold or resumed, and settles each turn once" do
      start(messages: [recorded[:messages].first.transform_keys(&:to_sym)])
      cold = stream(grant.id)
      cold.wait_frames(1)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      feed
      last = recorded[:events].last
      wait_for("the last turn settled") { get("turn", grant.id, turn_id: last["turn_id"]).first == 200 }
      frames_until(cold, last["type"])
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(leaks(cold.raw)).to eq([])

      cursors = cold.frames.map(&:id).compact
      expect(cursors.size).to be > 20
      cursors.each do |cursor|
        resumed = stream(grant.id, cursor: cursor)
        resumed.wait_frames(1) if cursor != cursors.last
        sleep 0.02 # sleep-ok: the replay after the cursor is written at once; nothing more comes
        expect(leaks(resumed.raw)).to eq([]), cursor
        resumed.stop
      end
      snapshot = get("snapshot", grant.id).last
      expect(leaks(JSON.generate(snapshot))).to eq([])
      # Its drawings too (the key-block turns' among them): no key text.
      expect(snapshot["drawings"].keys).to include("turn-key-chunks", "turn-key-texts", "turn-key-open", "turn-begin-split")
      prompts = snapshot["items"].select { |item| item["role"] == "user" && item["turn_id"] && !item["merged"] }.map { |item| item["turn_id"] }
      expect(prompts).to eq(prompts.uniq)
      expect(snapshot["state"]).to include("status" => "idle", "current_turn" => nil)
      # Its cursor, as a stream resumes from it.
      expect(snapshot["event_id"]).to eq("#{snapshot["event_seq"]}-#{cold.frames.last.id.split("-").last}")
      # Only the turns whose show differs from what streamed: a person's
      # merged line, a hard-cut line (P2 re-reads the view on each).
      expect(cold.frames.select { |f| f.event == "turn_settled" }.map { |f| f.data["turn_id"] }).to eq(%w[turn-merged turn-long])
      warn "participant audience: feed + settle of the recorded session #{(elapsed * 1000).round} ms" if ENV["AUDIENCE_COST"]
    end

    it "joins mid-turn from the turn's start (the owner's ring), then shows the turn once, settled from its messages" do
      events = recorded[:events]
      # Inside the key-over-chunks turn, after its BEGIN line streamed.
      at = events.index { |event| event["text"].to_s.include?("BEGIN RSA") } + 1
      start(messages: [recorded[:messages].first.transform_keys(&:to_sym)])
      feed(upto: at)
      live = stream(grant.id)
      join = live.wait_frames(1).first
      expect(join.event).to eq("snapshot")
      # Joined from the turn's start (the ring): its text so far, the key
      # block's BEGIN line seen, so its body withheld.
      expect(join.data.dig("session_state_snapshot", "current_turn")).to include("turn_id" => "turn-key-chunks", "blind" => false)
      expect(join.data.dig("session_state_snapshot", "replay").first).to include("type" => "turn_started")
      expect(join.data.dig("snapshot", "items").map { |item| item["turn_id"] }).not_to include("turn-key-chunks")
      expect(join.id).to match(/\A\d+-\h+\z/)
      feed(from: at)
      last = events.last
      wait_for("the recorded turns settled") do
        settled = get("turn", grant.id, turn_id: last["turn_id"])
        key_chunks = get("turn", grant.id, turn_id: "turn-key-chunks")
        settled.first == 200 && key_chunks.last["items"].to_a.last&.dig("content").to_s.include?("after")
      end
      frames_until(live, last["type"])
      expect(leaks(live.raw)).to eq([])
      snapshot = get("snapshot", grant.id).last
      prompts = snapshot["items"].select { |item| item["role"] == "user" && item["turn_id"] && !item["merged"] }.map { |item| item["turn_id"] }
      expect(prompts).to include("turn-key-chunks")
      expect(prompts).to eq(prompts.uniq)
      expect(leaks(JSON.generate(snapshot))).to eq([])
      key_turn = get("turn", grant.id, turn_id: "turn-key-chunks").last["items"]
      expect(key_turn.last["content"]).to include("after")
    end

    it "shows a running turn apart from the finished ones, blind when joined mid-turn, and the viewer's own queue" do
      start(messages: [recorded[:messages].first.transform_keys(&:to_sym)])
      mid = recorded[:events].index { |event| event["text"] == "On it.\n" }
      own_queued = recorded[:events].index { |event| event["type"] == "turn_enqueued" }
      feed(upto: own_queued + 1)
      # Attached while the viewer's own turn is queued: the seed lists it.
      snapshot = get("snapshot", grant.id).last
      expect(snapshot["state"]["queued"].map { |entry| entry["enqueued_id"] }).to eq(["e-own"])
      feed(from: own_queued + 1, upto: mid)
      wait_for("the queued turn running") { get("snapshot", grant.id).last.dig("state", "current_turn", "turn_id") == "turn-queued" }
      state = get("snapshot", grant.id).last["state"]
      expect(state).to include("status" => "running", "queued" => [])
      expect(state["current_turn"]).to include("turn_id" => "turn-queued", "mine" => true, "blind" => false)
      expect(state["replay"].first).to include("type" => "turn_started", "turn_id" => "turn-queued")
      expect(get("snapshot", grant.id).last["items"].map { |item| item["turn_id"] }).not_to include("turn-queued")
    end
  end

  # A first attach mid-turn takes the running turn from the owner's ring
  # (its events since its turn_started, in the hold that subscribes the
  # feed): the projector sees the turn from its start, so the turn's text
  # so far shows and a key block begun before the attach is still withheld.
  # With the turn's start gone from the ring it joins blind.
  describe "a first attach mid-turn" do
    let(:grant) { invite("Ana") }

    def turn_so_far(chunks)
      log.notify({ type: :turn_started, prompt: "show me", turn_id: "t1", origin: { client_id: "web:tab" } })
      chunks.each { |text| log.notify({ type: :generation_chunk, text: text, iteration: 1 }) }
    end

    def chunk_texts(frames) = frames.select { |f| f.event == "generation_chunk" }.sum("") { |f| f.data["text"] }

    it "shows the running turn from its start: its text so far in the snapshot's replay and the stream" do
      start
      turn_so_far(["Looking first.\n", "Then more.\n"])
      snapshot = get("snapshot", grant.id).last
      expect(snapshot.dig("state", "current_turn")).to include("turn_id" => "t1", "blind" => false, "prompt" => "show me")
      expect(snapshot.dig("state", "replay").map { |e| e["type"] }).to eq(%w[turn_started generation_chunk generation_chunk])
      live = stream(grant.id)
      join = live.wait_frames(1).first
      expect(join.data.dig("session_state_snapshot", "replay").sum("") { |e| e["text"].to_s }).to eq("Looking first.\nThen more.\n")
      log.notify({ type: :generation_chunk, text: "Live now.\n", iteration: 1 })
      frames = frames_until(live, "generation_chunk")
      expect(chunk_texts(frames)).to eq("Live now.\n")
    end

    it "still withholds a private key block the turn began before the attach" do
      start
      turn_so_far(["Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\n", "QUJD\n"])
      live = stream(grant.id)
      live.wait_frames(1)
      log.notify({ type: :generation_chunk, text: "REstd\n-----END OPENSSH PRIVATE KEY-----\nafter\n", iteration: 1 })
      log.notify({ type: :turn_completed, turn_id: "t1" })
      frames = frames_until(live, "turn_completed")
      expect(chunk_texts(frames)).to eq("after\n")
      replay = get("snapshot", grant.id).last
      expect(all_text(live.raw, replay)).not_to include("QUJD", "REstd")
      expect(JSON.generate(live.frames.first.data)).to include("Here:\\n[redacted]")
    end

    it "joins blind when the owner's ring no longer holds the turn's start" do
      start(ring_capacity: 4)
      turn_so_far(%W[one\n two\n three\n four\n five\n])
      snapshot = get("snapshot", grant.id).last
      expect(snapshot.dig("state", "current_turn")).to include("turn_id" => "t1", "blind" => true)
      expect(snapshot.dig("state", "replay").sum("") { |e| e["text"].to_s }).to eq("")
    end
  end

  describe "the show's conversation" do
    let(:grant) { invite("Ana") }
    let(:audience_cwd) { ParticipantStreamSession::CWD }

    # What chi web's show gives for +messages+ (the parity spec's read), as
    # a page compares it (no html or drawn stamp, a reply's text trimmed, no
    # time on a reply).
    def comparable(items)
      JSON.parse(JSON.generate(items)).map do |item|
        out = item.except("html", "drawn")
        out["role"] == "assistant" ? out.except("at").merge("content" => out["content"].to_s.strip) : out
      end
    end

    def show_items(messages)
      viewer = Samagotchi::ParticipantInput.viewer(grant.id, cwd: audience_cwd, secrets: -> { [owner_secret] })
      automatic = Samagotchi::ParticipantTurns.automatic_ids([], messages: messages)
      ParticipantChain.new(viewer).turn_items(Samagotchi::ParticipantTurns.display(messages, cwd: audience_cwd),
                                              automatic: automatic)
    end

    # The owner's events, each end with the messages up to its kept range.
    def feed_scenario(events, messages)
      events.each do |event|
        event = JSON.parse(JSON.generate(event), symbolize_names: true).merge(type: event["type"].to_sym)
        if Samagotchi::Events::TURN_END.include?(event[:type]) && event[:kept_to]
          log.synchronize do
            session.messages = messages[0...event[:kept_to]]
            log.notify(event)
          end
        else
          log.notify(event)
        end
      end
    end

    # The view once +live+ (a stream open before +events+ were fed) had
    # every turn's end: each settle comes in one step with its end.
    def settled_view(live, events)
      ended = ->(types) { types.count { |type| Samagotchi::Events::TURN_END.include?(type.to_sym) } }
      ends = ended.call(events.map { |event| event["type"] })
      wait_for("#{ends} turns ended in the view", seen: -> { live.frames.map(&:event) }) { ended.call(live.frames.map(&:event)) == ends }
      get("snapshot", grant.id).last
    end

    Dir[File.join(ParticipantStreamSession::SCENARIO_DIR, "*.json")].each do |file|
      name = File.basename(file, ".json")
      next if name == "rollback_rerun" # its messages are the rerun's only: its own example below

      it "gives the show's conversation for the #{name} scenario, attached before it" do
        data = JSON.parse(File.read(file))
        messages = data["messages"].map { |message| message.transform_keys(&:to_sym) }
        # The turns before its events' first (wake_turn's, reminder_only's turn-0) are history: backfilled.
        first_from = data["events"].filter_map { |event| event["kept_from"] }.min || messages.size
        start(messages: messages[0...first_from])
        live = stream(grant.id)
        live.wait_frames(1)
        feed_scenario(data["events"], messages)
        view = settled_view(live, data["events"])
        expect(comparable(view["items"])).to eq(comparable(show_items(messages))), name
        # Each turn a person's prompt opens has its drawing, made in the
        # worker (its start's prompt the item's), and the view on disk has the same.
        prompts = view["items"].select { |item| item["role"] == "user" && item["turn_id"] && !item["merged"] && !item["automatic"] }
        prompts.each do |item|
          expect(view.dig("drawings", item["turn_id"], "events", 0)).to include("type" => "turn_started", "prompt" => item["content"]), name
        end
        wait_for("the drawings on disk") { Samagotchi::AudienceViewStore.read(session_dir, "participant", grant.id)&.drawings == view["drawings"] }
      end
    end

    # No event tells a page of a drawing that came after the end, so a page
    # loaded between the two would keep plain rows.
    [false, true].each do |pending|
      it "never shows a turn as ended without its drawing#{" (its answer's display still pending)" if pending}" do
        drawing = Queue.new
        release = Queue.new
        allow_any_instance_of(ParticipantsBundle.projector_class).to receive(:turn_drawing).and_wrap_original do |original, *args|
          drawing << true
          release.pop
          original.call(*args)
        end
        start
        expect(get("snapshot", grant.id).first).to eq(200)
        log.notify({ type: :turn_started, turn_id: "t1", prompt: "go", origin: { client_id: "web:tab" } })
        log.notify({ type: :generation_chunk, iteration: 1, text: "Fine.\n" })
        end_turn({ type: :turn_completed, turn_id: "t1", display_pending: pending },
                 [{ role: "user", content: "go", turn_id: "t1" }, { role: "model", content: "Fine." }])
        expect(drawing.pop(timeout: 5)).to be(true)
        view = get("snapshot", grant.id).last
        expect([view.dig("state", "status"), view["items"]]).to eq(["running", []])
        release << true
        wait_for("t1 ended in the view") { (view = get("snapshot", grant.id).last).dig("state", "status") == "idle" }
        expect(view.dig("drawings", "t1", "events", 0)).to include("type" => "turn_started", "prompt" => "go")
      ensure
        release&.close
      end
    end

    it "drops a turn the owner rolled back, and one whose end kept nothing" do
      system = { role: "system", content: "You are chi." }
      start(messages: [system])
      expect(get("snapshot", grant.id).first).to eq(200)
      log.notify({ type: :turn_started, turn_id: "turn-first", prompt: "first", origin: { client_id: "web:tab" } })
      log.synchronize do
        session.messages = [system, { role: "user", content: "first", turn_id: "turn-first" }, { role: "model", content: "FIRST-ANSWER" }]
        log.notify({ type: :turn_completed, turn_id: "turn-first", kept_from: 1, kept_to: 3 })
      end
      log.notify({ type: :turn_started, turn_id: "turn-none", prompt: "NOTHING-KEPT", origin: { client_id: "web:tab" } })
      log.notify({ type: :turn_canceled, turn_id: "turn-none" })
      log.notify({ type: :turn_started, turn_id: "turn-second", prompt: "second", origin: { client_id: "web:tab" } })
      log.synchronize do
        session.messages = [system, { role: "user", content: "second", turn_id: "turn-second" }, { role: "model", content: "again" }]
        log.notify({ type: :turn_completed, turn_id: "turn-second", kept_from: 1, kept_to: 3 })
      end
      # Settled: the second turn in the view (before any settle it holds no FIRST-ANSWER either).
      wait_for("the rollback in the view") do
        body = JSON.generate(get("snapshot", grant.id).last)
        !body.include?("FIRST-ANSWER") && body.include?("again")
      end
      view = get("snapshot", grant.id).last
      expect(view["items"].map { |item| item["content"] }).to eq(%w[second again])
      expect(JSON.generate(view)).not_to include("NOTHING-KEPT")
    end

    # An automatic turn (a reminder's, a task's: no person sent it) shows
    # no prompt, whether the audience saw it start, joined it mid-turn,
    # was poisoned after it, or its seed failed: its own saved prompt says
    # whose it was.
    {
      "seen live" => :live,
      "joined mid-turn" => :mid_turn,
      "poisoned after it" => :poison,
      "joined mid-turn with the seed failing" => :seed_fails
    }.each do |how, mode|
      it "shows an automatic turn's prompt to nobody, #{how}" do
        allow(Samagotchi::ParticipantInput).to receive(:seed).and_raise("boom") if mode == :seed_fails
        start
        start_event = { type: :turn_started, turn_id: "t-auto", prompt: "AUTOMATIC-PROMPT", origin: { client_id: "automatic:reminder" } }
        expect(get("snapshot", grant.id).first).to eq(200) if %i[live poison].include?(mode)
        log.notify(start_event)
        expect(get("snapshot", grant.id).first).to eq(200) if %i[mid_turn seed_fails].include?(mode)
        log.notify({ type: :generation_chunk, iteration: 1, text: "Reminded.\n" })
        end_turn({ type: :turn_completed, turn_id: "t-auto" },
                 [{ role: "user", content: "AUTOMATIC-PROMPT", turn_id: "t-auto", client_id: "automatic:reminder" },
                  { role: "model", content: "Reminded.\n" }])
        if mode == :poison
          old = get("snapshot", grant.id).last["event_id"]
          allow_any_instance_of(ParticipantsBundle.projector_class).to receive(:event).and_raise("boom")
          log.notify({ type: :context_status, usage: { estimated_pct: 1 } })
          wait_for("a new epoch") { get("snapshot", grant.id).last["event_id"].split("-").last != old.split("-").last }
        end
        wait_for("t-auto's answer in the view") do
          turn = get("turn", grant.id, turn_id: "t-auto")
          turn.first == 200 && all_text(get("snapshot", grant.id).last, turn.last).include?("Reminded.")
        end
        view = all_text(get("snapshot", grant.id).last, get("turn", grant.id, turn_id: "t-auto").last)
        expect(view).not_to include("AUTOMATIC-PROMPT")
        expect(view).to include("Reminded.")
        expect(get("turn", grant.id, turn_id: "t-auto").last["items"].first).to include("automatic" => true, "content" => "")
      end
    end
  end

  describe "who sees what" do
    it "gives each viewer only their own queued turns and origins; another viewer's dequeue is bare" do
      ana = invite("Ana")
      bob = invite("Bob")
      start
      log.notify({ type: :turn_started, turn_id: "t0", prompt: "owner's", origin: { client_id: "web:tab" } })
      log.notify({ type: :turn_enqueued, enqueued_id: "e-ana", client_id: "participant:#{ana.id}", prompt: "ANA-ASK",
                   author: ana.author, delivery: "queue" })
      # Ana attaches after her turn was queued; Bob before his.
      ana_stream = stream(ana.id)
      bob_stream = stream(bob.id)
      ana_join = ana_stream.wait_frames(1).first
      bob_stream.wait_frames(1)
      expect(ana_join.data.dig("session_state_snapshot", "queued").map { |e| e["enqueued_id"] }).to eq(["e-ana"])
      log.notify({ type: :turn_enqueued, enqueued_id: "e-bob", client_id: "participant:#{bob.id}", prompt: "BOB-ASK",
                   author: bob.author, delivery: "queue" })
      log.notify({ type: :turn_dequeued, enqueued_id: "e-ana", client_id: "participant:#{ana.id}" })
      log.notify({ type: :turn_dequeued, enqueued_id: "e-bob", client_id: "participant:#{bob.id}" })
      log.notify({ type: :turn_completed, turn_id: "t0" })
      frames_until(ana_stream, "turn_completed")
      frames_until(bob_stream, "turn_completed")
      ana_out = ana_stream.frames.select { |f| f.event == "turn_dequeued" }.map { |f| f.data["enqueued_id"] }
      bob_out = bob_stream.frames.select { |f| f.event == "turn_dequeued" }.map { |f| f.data["enqueued_id"] }
      # Ana's dequeue is hers though she attached after it was queued (the seed).
      expect(ana_out).to eq(["e-ana", nil])
      expect(bob_out).to eq([nil, "e-bob"])
      expect(ana_stream.raw).not_to include("BOB-ASK", "e-bob")
      expect(bob_stream.raw).not_to include("ANA-ASK", "e-ana")
    end

    it "refuses and detaches a revoked viewer; any other grant id or shape is no_audience" do
      grant = invite
      bridge = start
      expect(get("snapshot", grant.id).first).to eq(200)
      live = stream(grant.id)
      live.wait_frames(1)
      Samagotchi::Participants.revoke(grants, session_id: session.id, id: grant.id, by: "owner", state_dir: state_dir)
      expect(live.wait_closed).to be(true)
      wait_for("detached") { bridge.audiences.instance("participant", grant.id).nil? }
      expect(get("snapshot", grant.id)).to eq([404, { "error" => "no_audience" }])
      expect(get("snapshot", "p_00000000")).to eq([404, { "error" => "no_audience" }])
      expect(get("snapshot", "p:#{grant.id}")).to eq([404, { "error" => "no_audience" }])
    end

    it "pays nothing for a session nobody was invited to" do
      bridge = start
      observers = log.instance_variable_get(:@observers).size
      bridge.audiences_tick
      expect(log.instance_variable_get(:@observers).size).to eq(observers)
      expect(Thread.list.select { |t| t.alive? && t.name.to_s.start_with?("audience") }).to be_empty
      expect(JSON.parse(File.read(File.join(session_dir, "bridge.json")))["audiences"]).to eq("participant" => 1)
    end

    it "attaches nobody ahead of an ask: an active grant with no reader costs no backfill, no subscriber, no thread" do
      grant = invite
      bridge = start(messages: [{ role: "user", content: "old", turn_id: "t1" }, { role: "model", content: "answer" }])
      observers = log.instance_variable_get(:@observers).size
      bridge.audiences_tick
      expect(bridge.audiences.instance("participant", grant.id)).to be_nil
      expect(log.instance_variable_get(:@observers).size).to eq(observers)
      expect(Thread.list.select { |t| t.alive? && t.name.to_s.start_with?("audience") }).to be_empty

      expect(get("snapshot", grant.id).last["items"].map { |item| item["content"] }).to eq(%w[old answer])
      expect(bridge.audiences.instance("participant", grant.id)).not_to be_nil
      expect(log.instance_variable_get(:@observers).size).to eq(observers + 1)
    end
  end

  # The view on disk (AudienceViewStore): the fold's finished turns,
  # written whole after the attach's backfill and each settle, one copy per
  # grant in the session's folder; what chi web shows with no worker.
  describe "the view on disk" do
    def view(grant_id) = Samagotchi::AudienceViewStore.read(session_dir, "participant", grant_id)

    def view_contents(grant_id) = view(grant_id)&.items&.map { |item| item["content"] }

    def turn(id, prompt, reply, author: nil)
      log.notify({ type: :turn_started, turn_id: id, prompt: prompt, origin: { client_id: "web:tab" }, **(author ? { author: author } : {}) })
      log.notify({ type: :generation_chunk, iteration: 1, text: reply })
      end_turn({ type: :turn_completed, turn_id: id },
               [{ role: "user", content: prompt, turn_id: id, **(author ? { author: author } : {}) }, { role: "model", content: reply }])
    end

    it "holds the backfill at attach, gains each turn, and loses a rolled-back one at the next turn's end" do
      grant = invite
      system = { role: "system", content: "You are chi." }
      start(messages: [system, { role: "user", content: "old", turn_id: "t0" }, { role: "model", content: "answer" }])
      live = stream(grant.id)
      live.wait_frames(1)
      wait_for("the backfill on disk") { view_contents(grant.id) == %w[old answer] }

      # A turn whose settle shows what streamed: no turn_settled, on disk still.
      turn("t1", "next", "fine\n")
      wait_for("t1 on disk", seen: -> { view(grant.id)&.items }) { view_contents(grant.id) == %w[old answer next fine] }
      frames_until(live, "turn_completed")
      expect(live.frames.map(&:event)).not_to include("turn_settled")

      log.synchronize { session.messages = [system] } # the owner's rollback
      turn("t2", "again", "redo\n")
      wait_for("the rollback on disk") { view_contents(grant.id) == %w[again redo] }
      expect(File.stat(File.join(session_dir, "view", "participant-#{grant.id}", "view.json")).mode & 0o777).to eq(0o600)
    end

    it "keeps one copy per viewer, each with only what is theirs" do
      ana = invite("Ana")
      bob = invite("Bob")
      start
      expect(get("snapshot", ana.id).first).to eq(200)
      expect(get("snapshot", bob.id).first).to eq(200)
      turn("t1", "ANA-ASK", "ok\n", author: ana.author)
      wait_for("both views hold t1") { [ana.id, bob.id].all? { |id| view_contents(id)&.include?("ANA-ASK") } }
      expect(Dir.children(File.join(session_dir, "view")).sort).to eq(["participant-#{ana.id}", "participant-#{bob.id}"].sort)
      expect(view(ana.id).items.first).to include("mine" => true)
      expect(view(bob.id).items.first).not_to have_key("mine")
    end

    it "never holds key text: the recorded session's view" do
      grant = invite("Ana")
      recorded = ParticipantStreamSession.build(author: grant.author)
      registration_cwd = ParticipantStreamSession::CWD
      allow(self).to receive(:audience_cwd).and_return(registration_cwd)
      start(messages: recorded[:messages].map { |message| message.transform_keys(&:to_sym) })
      expect(get("snapshot", grant.id).first).to eq(200)
      wait_for("the view on disk") { view(grant.id) }
      text = File.read(File.join(session_dir, "view", "participant-#{grant.id}", "view.json"))
      expect(ParticipantStreamSession::KEY_TEXT.select { |leak| text.include?(leak) }).to eq([])
      snapshot = get("snapshot", grant.id).last
      expect(view(grant.id).items).to eq(snapshot["items"])
      # Every turn drawn (no drawing file: each made from its messages), as in the view.
      expect(snapshot["drawings"].size).to be >= 13
      expect(view(grant.id).drawings).to eq(snapshot["drawings"])
    end

    it "writes nothing for a session nobody was invited to, nor for an active grant nobody asked about" do
      start(messages: [{ role: "user", content: "old", turn_id: "t0" }, { role: "model", content: "answer" }])
      turn("t1", "next", "fine\n")
      invite
      turn("t2", "more", "fine\n")
      sleep 0.2 # sleep-ok: nothing would write; give a wrong attach the time to
      expect(File.exist?(File.join(session_dir, "view"))).to be(false)
    end
  end

  describe "the worker's registration (Worker#audiences)" do
    # The bundle's declaration, as a worker that loaded it has it.
    def bundle_declared
      Samagotchi::Bridge::AudienceContract::Declared.new.tap { |declared| declared.declare(ParticipantsBundle.declaration) }
    end

    describe "audiences on plugin reload" do
      around { |example| with_config_home(File.join(root, "config")) { example.run } }
      around { |example| with_env("XDG_STATE_HOME" => File.join(root, "state")) { example.run } }

      after { @engine&.shutdown }

      def install_reload_participants
        require "samagotchi/memory_bundle/installer"
        @source = File.join(root, "participants-source")
        FileUtils.cp_r(File.expand_path("../lib/samagotchi/bundles/participants", __dir__), @source)
        Samagotchi::MemoryBundle::Installer.new(source: @source, name: "participants", scope: "system",
                                                strict: false, force: true, dev: true).run
      end

      def boot_reload_worker(installed: true)
        require "samagotchi/worker"
        require "samagotchi/reload_command"
        install_reload_participants if installed
        @engine = Samagotchi::Engine.new(client: client, kernel: kernel)
        @engine.session = session
        @worker = Samagotchi::Worker.allocate
        { session_id: session.id, state_dir: state_dir, session_dir: session_dir, session: session, engine: @engine }.each do |name, value|
          @worker.instance_variable_set(:"@#{name}", value)
        end
        registry = @worker.send(:audiences)
        hold_worker(session_dir)
        bridge = Samagotchi::Bridge.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: session.id,
                                        audiences: registry).start
        @bridges << bridge
        @worker.instance_variable_set(:@bridge, bridge)
        wait_for("the Bridge sidecar") { File.exist?(File.join(session_dir, "bridge.json")) }
        @port, @secret = JSON.parse(File.read(File.join(session_dir, "bridge.json"))).values_at("port", "secret")
        bridge
      end

      def edit_participants(drop: false)
        path = File.join(@source, "plugin.rb")
        text = File.read(path)
        text = text.sub(/    chi\.audience\(NAME,.*?seed: ->\(_viewer, value\) \{ value \}\)\n/m, "") if drop
        File.write(path, "#{text}\n# reload edit\n")
      end

      def reload_participants
        Samagotchi::ReloadCommand.new(engine: @engine).run("participants", confirm: true, user_ui: true)
      end

      def sidecar = JSON.parse(File.read(File.join(session_dir, "bridge.json")))

      it "updates the worker registry when participants reloads" do
        bridge = boot_reload_worker
        old = bridge.audiences.fetch("participant")
        edit_participants
        expect(reload_participants[1]).to eq(:ok)
        expect(bridge.audiences.fetch("participant")).not_to equal(old)
        expect(bridge.audiences.fetch("participant").projector).not_to equal(old.projector)
      end

      it "keeps the participant gate served throughout a reload that keeps the audience" do
        bridge = boot_reload_worker
        registry = bridge.audiences
        old = registry.fetch("participant")
        seen = []
        allow(registry).to receive(:swap).and_wrap_original do |original, *args|
          seen << @worker.send(:participant_audience_served?)
          result = original.call(*args)
          seen << @worker.send(:participant_audience_served?)
          result
        end
        edit_participants
        expect(reload_participants[1]).to eq(:ok)
        expect(seen).to eq([true, true])
        expect(registry.fetch("participant")).not_to equal(old)
      end

      it "refuses participant turns as unavailable and explains a dropped view" do
        boot_reload_worker
        grant = invite
        gate = Samagotchi::WorkerParticipantGate.new(engine: @engine, event_log: @engine.event_log, session: session,
                                                     session_id: session.id, state_dir: state_dir, session_dir: session_dir,
                                                     hook: "participants", audience_served: @worker.method(:participant_audience_served?))
        edit_participants(drop: true)
        text, status = reload_participants
        expect(status).to eq(:ok)
        expect(gate.refusal(grant.author)).to eq("unavailable")
        expect(text).to include("It has no participant view now")
      end

      it "rewrites the sidecar only when audience names or versions change" do
        bridge = boot_reload_worker
        allow(bridge).to receive(:audiences_changed!).and_call_original
        edit_participants
        expect(reload_participants[1]).to eq(:ok)
        expect(bridge).not_to have_received(:audiences_changed!)
        edit_participants(drop: true)
        expect(reload_participants[1]).to eq(:ok)
        expect(bridge).to have_received(:audiences_changed!).once
        expect(sidecar.fetch("audiences", {})).to eq({})
      end

      it "retains the bridge start time and epoch when rewriting the sidecar" do
        boot_reload_worker
        before = sidecar
        allow(Time).to receive(:now).and_return(Time.iso8601(before.fetch("started_at")) + 60)
        edit_participants(drop: true)
        expect(reload_participants[1]).to eq(:ok)
        expect(sidecar.values_at("started_at", "epoch")).to eq(before.values_at("started_at", "epoch"))
        expect(sidecar.fetch("audiences", {})).to eq({})
      end

      it "loads an audience bundle installed after the worker started" do
        bridge = boot_reload_worker(installed: false)
        require "yaml"
        require "digest"
        require "samagotchi/memory_bundle/installer"
        dir = File.join(root, "test-bundle")
        FileUtils.mkdir_p(dir)
        code = <<~RUBY
          class Plugin
            def register(chi)
              chi.audience "participant", contract: 1, interest: ["generation_chunk"], outputs: ["generation_chunk"],
                projector: ->(_) { ::ToyAudience::Projector.new }, fold: -> { ::ToyAudience::Fold.new }
            end
          end
        RUBY
        File.write(File.join(dir, "plugin.rb"), code)
        plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(code)}" }
        File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => "test-view", "version" => "1.0.0", "files" => {}, "plugin" => plugin))
        Samagotchi::MemoryBundle::Installer.new(source: dir, name: "test-view", scope: "system", strict: true, dev: true).run
        grant = invite
        expect(Samagotchi::ReloadCommand.new(engine: @engine).run("test-view", confirm: true, user_ui: true)[1]).to eq(:ok)
        expect(bridge.audiences.fetch("participant")).not_to be_nil
        expect(sidecar["audiences"]).to eq("participant" => 1)
        expect(get("snapshot", grant.id).first).to eq(200)
      end

      it "keeps the old registration, logs a failed build and reports trouble" do
        bridge = boot_reload_worker
        old = bridge.audiences.fetch("participant")
        allow(Samagotchi::Log).to receive(:exception).and_call_original
        allow(Samagotchi::AudienceRoles).to receive(:registration).and_raise("registration broke")
        edit_participants
        text, status = reload_participants
        expect(status).to eq(:ok)
        expect(bridge.audiences.fetch("participant")).to equal(old)
        expect(Samagotchi::Log).to have_received(:exception).with(:bridge, "audience_register_failed", kind_of(RuntimeError),
                                                                  audience: "participant", bundle: "participants")
        expect(text).to include("registration broke")
      end
    end

    it "registers the participants bundle's audience: its viewers the session's active participants, the owner's chi web token its secrets" do
      grant = invite
      audiences = worker_with(bundle_declared).send(:audiences)
      expect(audiences.to_sidecar).to eq("participant" => 1)
      registration = audiences.fetch("participant")
      expect(registration.role).to eq(:participant)
      expect(registration.viewers.call).to eq([grant.id])
      expect(registration.active.call(grant.id)).to be(true)
      expect(registration.viewer_valid.call(grant.id)).to be(true)
      expect(Samagotchi::AudienceRoles::PARTICIPANT_VIEWER).to eq(Samagotchi::Grants::ID_RE)
      token = "chi-web-token-#{"z" * 30}"
      Samagotchi::Web::Token.write(Samagotchi::Web::Token.path, token)
      expect(registration.secrets.call).to eq([token, Samagotchi::Web::Token.loopback_cookie(token)])
      # Core's input filter in front of its projector, the session's folder for core's Redact after it.
      expect(registration.filter.call(grant.id)).to be_a(Samagotchi::ParticipantInput)
      expect(registration.projector.call(grant.id)).to be_a(ParticipantsBundle.projector_class)
      expect(registration.cwd).to eq(session.working_directory)
    end

    def worker_with(declared)
      require "samagotchi/worker"
      engine = Struct.new(:audience_declarations, :audiences_changed).new(declared)
      Samagotchi::Worker.allocate.tap do |worker|
        { session_id: session.id, state_dir: state_dir, session_dir: session_dir, session: session, engine: engine }.each do |name, value|
          worker.instance_variable_set(:"@#{name}", value)
        end
      end
    end

    # The seam (chi.audience): whichever bundle declared it, with core's who-fields.
    it "registers a bundle's participant audience with core's who-fields and input filter" do
      grant = invite
      declared = Samagotchi::Bridge::AudienceContract::Declared.new
      projector = Class.new(ParticipantsBundle.projector_class)
      api = Samagotchi::Plugin::Api.new(bundle: "participants", label: "plugin.rb (bundle participants)",
                                        registries: Samagotchi::Plugin::Registries.new(audiences: declared))
      api.audience("participant", contract: 1, interest: %w[generation_chunk], outputs: %w[generation_chunk],
                                  projector: ->(_viewer) { projector.new }, fold: -> { ParticipantsBundle.fold_class.new })
      api.commit!

      registration = worker_with(declared).send(:audiences).fetch("participant")
      expect(registration.projector.call(grant.id)).to be_a(projector)
      expect(registration.filter.call(grant.id)).to be_a(Samagotchi::ParticipantInput)
      expect(registration.viewers.call).to eq([grant.id])
      expect(registration.interest).to include("generation_chunk", "turn_started")
      expect(registration.outputs.to_a).to contain_exactly("generation_chunk", "turn_settled")
    end

    it "serves no participant audience without the participants bundle, nor with plugins off" do
      expect(worker_with(Samagotchi::Bridge::AudienceContract::Declared.new).send(:audiences).to_sidecar).to eq({})
      expect(worker_with(nil).send(:audiences).to_sidecar).to eq({})
    end

    # WorkerParticipantGate's audience_served (R2b): a participant's turns
    # are refused ("unavailable") until the bundle's audience is registered.
    it "says whether it serves the participant audience, false before its audiences are built" do
      without = worker_with(Samagotchi::Bridge::AudienceContract::Declared.new)
      expect(without.send(:participant_audience_served?)).to be(false)
      without.send(:audiences)
      expect(without.send(:participant_audience_served?)).to be(false)
      with = worker_with(bundle_declared).tap { |worker| worker.send(:audiences) }
      expect(with.send(:participant_audience_served?)).to be(true)
    end

    it "logs an audience that fails to register and still serves the others" do
      declared = bundle_declared
      declared.declare(ParticipantsBundle.declaration.with(name: "Bad Name", bundle: "broken"))
      allow(Samagotchi::Log).to receive(:exception).and_call_original
      audiences = worker_with(declared).send(:audiences)

      expect(audiences.to_sidecar).to eq("participant" => 1)
      expect(Samagotchi::Log).to have_received(:exception)
        .with(:bridge, "audience_register_failed", ArgumentError, audience: "Bad Name", bundle: "broken")
    end
  end

  # The owner's requirement: a participant-side failure never breaks or
  # slows the owner's work. Each part raising (the projector, display,
  # settle, gate, seed) costs the audience only (a poison, a degrade, a detach).
  describe "failure isolation" do
    def owner_bytes(bridge)
      owner = http.stream("/session/#{session.id}/stream")
      owner.wait_frames(5)
      owner.raw.gsub(bridge.epoch, "EPOCH").gsub(": ping\r\n\r\n", "")
    end

    def owner_turn(id)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      log.notify({ type: :turn_started, turn_id: id, prompt: "p", origin: { client_id: "web:tab" } })
      log.notify({ type: :generation_chunk, iteration: 1, text: "fine\n" })
      end_turn({ type: :turn_completed, turn_id: id }, [{ role: "user", content: "p", turn_id: id }, { role: "model", content: "fine\n" }])
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    # The owner's turn t0, running while the block (an attach) runs.
    def running_turn_ends
      log.notify({ type: :turn_started, turn_id: "t0", prompt: "p", origin: { client_id: "web:tab" } })
      yield if block_given?
      end_turn({ type: :turn_completed, turn_id: "t0" }, [{ role: "user", content: "p", turn_id: "t0" }])
    end

    def hit!(*)
      @hits << true
      raise "boom"
    end

    # Each failure, and what it costs the audience: a poison (a new epoch, or
    # detached after three) or a degrade (the turn keeps what streamed; no seed).
    {
      "the projector raises" => [:poison, -> { allow_any_instance_of(ParticipantsBundle.projector_class).to receive(:event) { hit! } }],
      "the display raises" => [:degrade, -> { allow(Samagotchi::ParticipantTurns).to receive(:display) { hit! } }],
      "the settle raises" => [:poison, lambda {
        calls = 0
        allow_any_instance_of(ParticipantsBundle.fold_class).to receive(:settle).and_wrap_original do |original, *args, **kwargs|
          calls += 1
          calls == 1 ? hit! : original.call(*args, **kwargs)
        end
      }],
      "the gate raises" => [:poison, -> { allow_any_instance_of(Samagotchi::Bridge::AudienceGate).to receive(:event) { hit! } }],
      "the seed raises" => [:degrade, -> { allow(Samagotchi::ParticipantInput).to receive(:seed) { hit! } }]
    }.each do |what, (cost, failure)|
      it "keeps the owner's turn, stream and Bridge whole when #{what}; the audience only #{cost == :poison ? "poisons" : "degrades"}" do
        want = begin
          start(register: false)
          running_turn_ends
          owner_turn("t1")
          owner_bytes(@bridges.last)
        ensure
          @clients.each(&:stop)
          @bridges.each(&:stop)
          @clients.clear
          @bridges.clear
        end

        @hits = Queue.new
        grant = invite
        instance_exec(&failure)
        bridge = start
        # Attached mid-turn: the seed has a running turn to read.
        first = nil
        running_turn_ends do
          status, first = get("snapshot", grant.id)
          expect(status).to eq(200)
        end
        expect(owner_turn("t1")).to be < 1.0
        expect(owner_bytes(bridge)).to eq(want)
        expect(owner_turn("t2")).to be < 1.0
        # The worker keeps serving: the owner's next read answers.
        expect(http.get("/session/#{session.id}/snapshot").first).to eq(200)
        wait_for("the failure reached") { !@hits.empty? }
        if cost == :poison
          if what == "the settle raises"
            wait_for("a new epoch") do
              now_status, now = get("snapshot", grant.id)
              now_status == 200 && now["event_id"].split("-").last != first["event_id"].split("-").last
            end
            expect(get("snapshot", grant.id).first).to eq(200)
          else
            wait_for("a new epoch or a detach") do
              now_status, now = get("snapshot", grant.id)
              now_status == 404 || now["event_id"].split("-").last != first["event_id"].split("-").last
            end
          end
        else
          expect(get("snapshot", grant.id).last["event_id"].split("-").last).to eq(first["event_id"].split("-").last)
        end
      end
    end

    # The owner's rule for the view on disk: its write failing (a full
    # disk) or hanging (a stuck disk) costs the participant's file only,
    # never the owner's turn, stream or show, nor the participant's live view.
    {
      "raises (a full disk)" => ->(_release) { raise Errno::ENOSPC, "view.json" },
      "hangs (a stuck disk)" => ->(release) { release.pop(timeout: 10) }
    }.each do |how, write|
      it "keeps the owner whole and the participant's stream live when the view's write #{how}" do
        want = begin
          start(register: false)
          running_turn_ends
          owner_turn("t1")
          owner_bytes(@bridges.last)
        ensure
          @clients.each(&:stop)
          @bridges.each(&:stop)
          @clients.clear
          @bridges.clear
        end

        release = Queue.new
        writes = Queue.new
        allow(Samagotchi::AudienceViewStore).to receive(:write) do
          writes << true
          write.call(release)
        end
        grant = invite
        bridge = start
        first = nil
        running_turn_ends do
          status, first = get("snapshot", grant.id)
          expect(status).to eq(200)
        end
        live = stream(grant.id, cursor: first["event_id"])
        expect(owner_turn("t1")).to be < 1.0
        expect(owner_bytes(bridge)).to eq(want)
        expect(owner_turn("t2")).to be < 1.0
        expect(http.get("/session/#{session.id}/snapshot").first).to eq(200)
        wait_for("the view's write tried") { !writes.empty? }
        unless how.start_with?("hangs")
          # Its live stream goes on: each turn's frames, same epoch.
          frames_until(live, "turn_completed")
          wait_for("t2 in the participant's stream") { live.frames.count { |f| f.event == "turn_completed" } >= 3 }
          expect(get("snapshot", grant.id).last["event_id"].split("-").last).to eq(first["event_id"].split("-").last)
        end
        expect(File.exist?(File.join(session_dir, "view"))).to be(false)
      ensure
        release&.close
      end
    end
  end
end
