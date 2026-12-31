# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/analytics_file"
require "samagotchi/audience_view_store"
require "samagotchi/memory_bundle/installer"
require "yaml"
require_relative "../support/worker_links"
require_relative "../support/old_participants_manifest"

# A participant's GET /api/sessions/:id (Web::ParticipantShow): the main
# page's read in the owner's shape, every value filtered. Its leak cases
# are participant_review_spec's and participant_red_team_spec's.
RSpec.describe Samagotchi::Web::App, "a participant's show" do
  include WorkerLinks
  include OldParticipantsManifest

  let(:owner_token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:lan_ip) { "192.168.1.55" }
  let(:root) { File.realpath(Dir.mktmpdir("web-participant-show")) }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:app) do
    described_class.new(state_dir: state_dir, bridge_wait_timeout: 0, grants: grants, lan: { ip: lan_ip, token: owner_token })
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      s.title = "plan review"
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir) }
  let(:author) { issued.grant.author }
  let(:client_id) { "participant:#{issued.grant.id}" }
  let(:own_image) { { "file" => "images/0123456789abcdef.png", "name" => "s.png", "width" => 3, "height" => 2 } }
  let(:snapshot) do
    { "snapshot" => {
        "messages" => [{ "role" => "user", "content" => "earlier", "turn_id" => "t0" },
                       { "role" => "model", "content" => "ok" }],
        "current_turn" => { "prompt" => "owner's question", "turn_id" => "live-1", "origin" => { "client_id" => "web:1" },
                            "generation" => { "thinking_only" => true, "age" => 2.5, "model" => "SECRET-GEN" },
                            "parts" => [{ "kind" => "text", "text" => "Let me check", "iteration" => 1 },
                                        { "kind" => "tool", "tool" => "read", "params" => "TOOL-PARAMS", "status" => "running",
                                          "iteration" => 1, "call_index" => 0,
                                          "ref" => { "kind" => "file", "path" => File.join(root, "docs", "plan.md"), "line" => 3 } }] },
        "queued" => [{ "enqueued_id" => "e1", "client_id" => client_id, "prompt" => "mine", "author" => author,
                       "delivery" => "queue",
                       "images" => [{ "file" => "images/0123456789abcdef.png", "name" => "s.png", "width" => 3, "height" => 2,
                                      "source" => "SOURCE-OF-IMAGE", "bytes" => 77, "mime" => "image/png" },
                                    { "file" => "IMAGE-FILE" }] },
                     { "enqueued_id" => "e2", "client_id" => "web:1", "prompt" => "owner's next" }],
        "event_id" => "12-ep"
      },
      "session_state_snapshot" => {
        "status" => "running", "event_seq" => 12,
        "metrics" => { "turn_records" => [{ "id" => "t0", "started_at" => "2026-11-13T10:00:00Z", "duration_ms" => 1200,
                                            "decode_tps" => 42.0, "tps_source" => "server", "cost" => 4.32,
                                            "model" => "RECORD-MODEL", "author" => "p:other", "cancellation_reason" => "x",
                                            "chi_version" => "CHI-VERSION", "thinking" => "THINKING-LEVEL",
                                            "llm_context" => "CONTEXT-LAYERS", "toolkit" => "TOOLKIT-LABEL" }],
                       "tool_records" => [{ "id" => "r1", "guardrail" => { "judgment_id" => "JUDGMENT-ID" } }],
                       "active_turn" => { "id" => "live-1", "started_at" => "2026-11-13T10:01:00Z", "duration_ms" => 900,
                                          "model" => "ACTIVE-MODEL" },
                       "context" => { "used_tokens" => 1800, "window_tokens" => 10_000, "source" => "SOURCE-X" },
                       "tokens" => { "cost" => 9.87 }, "model_segments" => [{ "cost" => 6.54 }],
                       "memory_index" => { "names" => ["INDEX-MEMORY"] }, "side" => { "cost_sum" => 3.21 } }
      } }
  end
  # The participant's audience snapshot (the worker's Bridge: their own
  # projected copy, already filtered): the finished turns' items and the
  # fold's state, at its own cursor.
  let(:audience) do
    { "items" => [{ "role" => "user", "content" => "earlier", "turn_id" => "t0" }, { "role" => "assistant", "content" => "ok" }],
      "state" => {
        "status" => "running", "waiting" => nil,
        "current_turn" => { "turn_id" => "live-1", "prompt" => "owner's question", "blind" => false },
        "replay" => [{ "type" => "turn_started", "turn_id" => "live-1", "prompt" => "owner's question" },
                     { "type" => "generation_chunk", "text" => "Let me check", "iteration" => 1 },
                     { "type" => "tool_call_started", "tool" => "read", "iteration" => 1, "call_index" => 0,
                       "ref" => { "kind" => "file", "path" => "docs/plan.md", "line" => 3 } },
                     { "type" => "turn_enqueued", "enqueued_id" => "e1" }],
        "queued" => [{ "enqueued_id" => "e1", "client_id" => client_id, "prompt" => "mine", "author" => author,
                       "delivery" => "queue", "images" => [own_image] }]
      },
      "event_seq" => 3, "event_id" => "3-aud" }
  end
  # The keys a participant's show may have that the owner's has not: the
  # viewer's own fields beside Viewer's, the verdicts', and the panels their
  # bar shows (the owner's ride GET …/context).
  let(:extra_top) { %w[fresh_running panels] }
  let(:extra_session) { %w[verify_unavailable] }

  before do
    stub_snapshot_get(app, session.id, snapshot)
    # The routes that still read the snapshot by JSON (the working set's) keep their stub.
    allow(app).to receive(:bridge_get_json).with(session.id, "snapshot").and_return(snapshot)
    stub_audience_get(app, session.id, issued.grant.id, audience, state: snapshot["session_state_snapshot"])
  end

  after { FileUtils.remove_entry(root) }

  def read(bearer, query = "")
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}#{query}")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{bearer}"
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.join)]
  end

  it "has the owner's keys and no other but the verdicts'; nothing a participant never gets has a value" do
    _status, owner = read(owner_token)
    status, body = read(issued.token)
    expect(status).to eq(200)
    expect(body.keys - owner.keys).to match_array(extra_top)
    expect(owner.keys - body.keys - %w[objectives turn_drawings]).to eq([])
    expect(body["session"].keys - owner["session"].keys).to match_array(extra_session)
    expect(body["session"]).not_to have_key("thinking")
    expect(body["running_command"]).to be_nil
    %w[history queued_commands init_tasks cards commands].each { |key| expect(body[key]).to eq([]), key }
    %w[failed_turn recap saved_recap continue_offer guardrail_warning plugin_warning pending_question editor_url].each do |key|
      expect(body[key]).to be_nil, key
    end
  end

  it "never gives a participant the question the owner's page draws, one opened before the turn too" do
    question = { "id" => "q9", "kind" => "hook", "question" => "SECRET?", "options" => %w[A B], "status" => "pending" }
    snapshot["snapshot"]["current_turn"].delete("pending_question")
    snapshot["snapshot"]["pending_question"] = question
    stub_snapshot_get(app, session.id, snapshot)

    expect(read(owner_token).last["pending_question"]).to include("id" => "q9")
    body = read(issued.token).last
    expect(body["pending_question"]).to be_nil
    expect(JSON.generate(body)).not_to include("SECRET?")
  end

  it "gives the conversation, the running turn, its replay and the cursor from their audience, never the owner's snapshot" do
    body = read(issued.token).last
    expect(body["messages"].map { |m| m["content"] }).to eq(%w[earlier ok])
    expect(body["current_turn"]).to eq("turn_id" => "live-1", "prompt" => "owner's question", "blind" => false)
    # The turn's events, then the viewer's own queued turn (once: the fold's
    # own turn_enqueued is the queue's, not the replay's).
    expect(body["replay"].map { |event| event["type"] }).to eq(%w[turn_started generation_chunk tool_call_started turn_enqueued])
    expect(body["replay"].last).to eq("type" => "turn_enqueued", "enqueued_id" => "e1", "client_id" => client_id,
                                      "prompt" => "mine", "author" => author, "delivery" => "queue", "images" => [own_image])
    expect(body.values_at("last_event_id", "last_event_seq", "live_read")).to eq(["3-aud", 3, "ok"])
    expect(app).not_to have_received(:bridge_get).with(session.id, "snapshot")
  end

  it "starts a turn it joined blind with its turn_started, made from the running turn" do
    audience["state"]["current_turn"] = { "turn_id" => "live-1", "prompt" => "owner's question", "blind" => true }
    audience["state"]["replay"] = [{ "type" => "tool_call_started", "tool" => "read", "iteration" => 1, "call_index" => 0 }]
    body = read(issued.token).last
    expect(body["replay"].first(2)).to eq([{ "type" => "turn_started", "turn_id" => "live-1", "prompt" => "owner's question" },
                                           { "type" => "tool_call_started", "tool" => "read", "iteration" => 1, "call_index" => 0 }])
  end

  # Without their audience's snapshot the show reads their view on disk
  # (AudienceViewStore: the worker's last write for their grant), never
  # the session file, and says why in one fixed line; it never looks live
  # (no cursor, bridge_up false).
  describe "without their live view: their view on disk" do
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
    let(:view_items) { [{ "role" => "user", "content" => "seen", "turn_id" => "s0" }, { "role" => "assistant", "content" => "last visit" }] }

    def write_view(grant_id = issued.grant.id, items = view_items)
      Samagotchi::AudienceViewStore.write(session_dir, "participant", grant_id, items: items)
    end

    def no_worker = allow(app).to(receive(:worker_link).and_return(none_link))

    def unlive(body)
      expect(body.values_at("last_event_id", "last_event_seq", "current_turn", "replay", "queued")).to eq([nil, nil, nil, [], []])
      expect(body.dig("session", "bridge_up")).to be(false)
    end

    before do
      # The session file holds a conversation the participant's show never reads.
      session.messages = [{ role: "user", content: "FILE-PROMPT", turn_id: "f0" }, { role: "model", content: "FILE-ANSWER" }]
      session.save(state_dir: state_dir)
    end

    it "no worker, a view: their last visit's conversation and the line saying so" do
      no_worker
      write_view
      body = read(issued.token).last
      expect(body["messages"].map { |m| m["content"] }).to eq(["seen", "last visit"])
      expect(body["live_read"]).to eq("none")
      expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::LAST_VISIT)
      unlive(body)
      expect(JSON.generate(body)).not_to include("FILE-PROMPT", "FILE-ANSWER")
    end

    it "no worker, no view (an invite to a stopped session): an empty conversation and the not-running line" do
      no_worker
      session.status = Samagotchi::Session::STATUS_STOPPED
      session.save(state_dir: state_dir)
      body = read(issued.token).last
      expect(body["messages"]).to eq([])
      expect(body.dig("session", "status")).to eq("stopped")
      expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::NOT_RUNNING)
      expect(body.dig("viewer", "session_stopped")).to be(true)
      unlive(body)
      expect(JSON.generate(body)).not_to include("FILE-PROMPT", "FILE-ANSWER")
    end

    it "a stopped session with a view: the view, status stopped, the last-visit line" do
      no_worker
      write_view
      session.status = Samagotchi::Session::STATUS_STOPPED
      session.save(state_dir: state_dir)
      body = read(issued.token).last
      expect(body["messages"].map { |m| m["content"] }).to eq(["seen", "last visit"])
      expect(body.dig("session", "status")).to eq("stopped")
      expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::LAST_VISIT)
    end

    it "reads only their own grant's view, whatever the query says" do
      other = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Bea", state_dir: state_dir).grant
      no_worker
      write_view(other.id, [{ "role" => "user", "content" => "BEA-ONLY", "turn_id" => "b0" }])
      body = read(issued.token, "?viewer=#{other.id}").last
      expect(body["messages"]).to eq([])
      expect(JSON.generate(body)).not_to include("BEA-ONLY")
      write_view
      expect(read(issued.token, "?viewer=#{other.id}").last["messages"].map { |m| m["content"] }).to eq(["seen", "last visit"])
    end

    it "a garbled or other-version view reads as none: 200, an empty conversation and the not-running line; the owner's show as before" do
      no_worker
      owner_before = read(owner_token)
      folder = Samagotchi::AudienceViewStore.dir(session_dir, "participant", issued.grant.id)
      FileUtils.mkdir_p(folder)
      ["{\"v\":1,\"items\":[", JSON.generate(v: 2, items: view_items)].each do |garbled|
        File.write(File.join(folder, "view.json"), garbled)
        status, body = read(issued.token)
        expect(status).to eq(200)
        expect(body["messages"]).to eq([])
        expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::NOT_RUNNING)
        expect(read(owner_token)).to eq(owner_before)
      end
    end

    it "a worker that serves them no audience (an older one): the view, no cursor and the no-audience line" do
      stub_snapshot_get(app, session.id, snapshot, audiences: {})
      stub_audience_get(app, session.id, issued.grant.id, audience, state: snapshot["session_state_snapshot"])
      write_view
      body = read(issued.token).last
      expect(body["messages"].map { |m| m["content"] }).to eq(["seen", "last visit"])
      expect(body["live_read"]).to eq("no_audience")
      expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::NO_AUDIENCE)
      unlive(body)
      expect(app).not_to have_received(:bridge_get).with(session.id, Samagotchi::BridgeClient.audience_path("participant", "snapshot", viewer: issued.grant.id))
    end

    # LOW1: a worker that lists the audience but answers 404 (its backfill
    # not ready in time, the viewer struck out) failed; it isn't an older worker.
    it "a worker that serves the audience but refuses or fails the read: failed, the view and the failed line" do
      write_view
      [[404, { "error" => "no_audience" }], [500, { "error" => "audience_error" }], [nil, nil]].each do |status, refusal|
        stub_audience_get(app, session.id, issued.grant.id, refusal, status: status, state: snapshot["session_state_snapshot"])
        body = read(issued.token).last
        expect(body["live_read"]).to eq("failed"), status.inspect
        expect(body["messages"].map { |m| m["content"] }).to eq(["seen", "last visit"])
        expect(body.dig("viewer", "live_unavailable")).to eq(Samagotchi::ParticipantMessages::LIVE_VIEW_FAILED)
        unlive(body)
      end
    end

    it "never adds a line when the live view answers" do
      write_view
      body = read(issued.token).last
      expect(body["live_read"]).to eq("ok")
      expect(body["viewer"]).not_to have_key("live_unavailable")
      expect(body["messages"].map { |m| m["content"] }).to eq(%w[earlier ok])
    end
  end

  # Each finished turn's drawing is the audience's (made in the worker:
  # ParticipantDrawings, spec/participant_drawings_spec.rb), drawn for each
  # turn the conversation opens; chi web only stamps the items.
  # chi web's show and its light re-reads read neither the owner's
  # conversation (the session's messages file) nor its drawings
  # (turn_drawings.jsonl) for a participant. Live or stopped, with the
  # drawings gone and the messages file's text garbage (its size kept: a
  # short one is a broken session, a 404), they are whole: from their
  # audience, else their view on disk.
  describe "neither the owner's messages nor their drawings" do
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
    let(:drawing) do
      { "t0" => { "events" => [{ "type" => "turn_started", "turn_id" => "t0", "prompt" => "earlier" },
                               { "type" => "generation_chunk", "text" => "ok", "iteration" => 1 }],
                  "end" => { "type" => "turn_completed", "turn_id" => "t0" } } }
    end

    before do
      session.messages = [{ role: "user", content: "FILE-PROMPT", turn_id: "t0" }, { role: "model", content: "FILE-ANSWER" }]
      session.save(state_dir: state_dir)
      owner_files = Dir[File.join(session_dir, "messages-*.jsonl")]
      expect(owner_files).not_to be_empty # the conversation is in its own file (session.split_messages)
      drawings_file = File.join(session_dir, "turn_drawings.jsonl")
      File.write(drawings_file, "#{JSON.generate(v: 1, turn_id: "t0", kind: "completed", from: 0, to: 2, from_digest: "x",
                                                 to_digest: "y", drawing: { prompt: "FILE-DRAWING" }, end: {})}\n")
      # The owner's messages file stays its size (a listing checks it) with
      # none of its text: a read of it would show.
      owner_files.each { |file| File.binwrite(file, "x" * File.size(file)) }
      FileUtils.rm(drawings_file)
      allow_any_instance_of(Samagotchi::Session).to receive(:messages).and_raise("the owner's messages were read")
    end

    def whole(body, drawn: true)
      expect(body["messages"].map { |m| m["content"] }).to eq(%w[earlier ok])
      expect(body["turn_drawings"]).to eq(drawing) if drawn
      expect(JSON.generate(body)).not_to include("FILE-PROMPT", "FILE-ANSWER", "FILE-DRAWING")
    end

    it "live: the show and ?tail from their audience" do
      audience["drawings"] = drawing
      status, body = read(issued.token)
      expect([status, body["live_read"]]).to eq([200, "ok"])
      whole(body)
      status, tail = read(issued.token, "?tail=1")
      expect([status, tail["messages"].map { |m| m["content"] }]).to eq([200, ["ok"]])
      expect(app).not_to have_received(:bridge_get).with(session.id, "snapshot")
      light_reads
    end

    def light_reads
      status, brief = read(issued.token, "?brief=1")
      expect([status, brief.dig("session", "id"), brief.dig("session", "title")]).to eq([200, session.id, "plan review"])
      expect(read(issued.token, "?timing=1").first).to eq(200)
      expect(read(issued.token, "?cards=1")).to eq([200, { "cards" => [] }])
    end

    it "a broken session (the owner's messages file short): a 404, as a corrupt file is" do
      allow(app).to receive(:worker_link).and_return(none_link)
      Samagotchi::AudienceViewStore.write(session_dir, "participant", issued.grant.id, items: audience["items"], drawings: drawing)
      owner_file = Dir[File.join(session_dir, "messages-*.jsonl")].first
      File.truncate(owner_file, File.size(owner_file) - 1)

      status, body = read(issued.token)
      expect([status, body.keys]).to eq([404, %w[error detail]])
      expect(body.to_s).not_to include("committed bytes")
      expect(read(issued.token, "?brief=1").first).to eq(404)
      # The owner's 404 carries the words (the page shows them, damaged_session.js).
      words = "#{File.basename(owner_file)} holds #{File.size(owner_file)} of its #{File.size(owner_file) + 1} committed bytes"
      expect(read(owner_token)).to eq([404, { "error" => "not_found", "detail" => "Session file corrupted (#{session.id}): #{words}",
                                              "damaged" => words }])
    end

    it "stopped: the show and ?tail from their view on disk" do
      allow(app).to receive(:worker_link).and_return(none_link)
      Samagotchi::AudienceViewStore.write(session_dir, "participant", issued.grant.id, items: audience["items"], drawings: drawing)
      status, body = read(issued.token)
      expect([status, body["live_read"]]).to eq([200, "none"])
      whole(body)
      status, tail = read(issued.token, "?tail=1")
      expect([status, tail["messages"].map { |m| m["content"] }]).to eq([200, ["ok"]])
      light_reads
    end
  end

  it "stamps each finished turn the audience drew with its id, and draws only those" do
    audience["drawings"] = { "t0" => { "events" => [{ "type" => "turn_started", "turn_id" => "t0", "prompt" => "earlier" }],
                                       "end" => { "type" => "turn_completed", "turn_id" => "t0" } },
                             "t-unshown" => { "events" => [], "end" => { "type" => "turn_completed" } } }
    body = read(issued.token).last
    expect(body["messages"].map { |m| m["drawn"] }).to eq(%w[t0 t0])
    expect(body["turn_drawings"]).to eq("t0" => audience["drawings"]["t0"])
  end

  it "draws nothing from an audience without drawings (a worker older than them): plain rows" do
    body = read(issued.token).last
    expect(body["messages"].map { |m| m["drawn"] }).to eq([nil, nil])
    expect(body).not_to have_key("turn_drawings")
  end

  # ?tail=1 answers from the same reads as the show: the audience's
  # snapshot, else their view on disk; never the session file.
  it "answers ?tail=1 from their view on disk without a worker, never the session file" do
    allow(app).to receive(:worker_link).and_return(none_link)
    session.messages = [{ role: "user", content: "FILE-PROMPT", turn_id: "t1" }, { role: "model", content: "FILE-ANSWER" }]
    session.save(state_dir: state_dir)
    Samagotchi::AudienceViewStore.write(Samagotchi::Session.session_dir(session.id, state_dir: state_dir), "participant", issued.grant.id,
                                        items: [{ "role" => "user", "content" => "asked", "turn_id" => "v1" },
                                                { "role" => "assistant", "content" => "from the view" },
                                                { "role" => "user", "content" => "next", "turn_id" => "v2" },
                                                { "role" => "assistant", "content" => "latest" }])
    body = read(issued.token, "?tail=1").last
    expect(body["messages"].map { |m| [m["role"], m["content"]] }).to eq([%w[assistant latest]])
    expect(read(issued.token, "?tail=1&turn_id=v1").last["messages"].map { |m| m["content"] }).to eq(["from the view"])
    expect(JSON.generate(body)).not_to include("FILE-PROMPT", "FILE-ANSWER")
  end

  it "shows a running session as idle in show and tail when there is no current turn" do
    expect(read(issued.token).last.dig("session", "status")).to eq("running")
    expect(read(issued.token, "?tail=1").last.dig("session", "status")).to eq("running")

    snapshot["snapshot"]["current_turn"] = nil
    audience["state"]["current_turn"] = nil

    expect(read(issued.token).last.dig("session", "status")).to eq("idle")
    expect(read(issued.token, "?tail=1").last.dig("session", "status")).to eq("idle")
  end

  it "lists the viewer's own queued turns in the owner's shape with their stored image refs, never another's prompt" do
    body = read(issued.token).last
    expect(body["queued"]).to eq([{ "enqueued_id" => "e1", "client_id" => client_id, "prompt" => "mine", "author" => author,
                                    "delivery" => "queue", "images" => [own_image] }])
    expect(JSON.generate(body)).not_to include("owner's next")
  end

  it "names the viewer: kind, id, name, can, client id, mode, cap and usage, and whether the session is stopped" do
    viewer = read(issued.token).last["viewer"]
    expect(viewer).to include("kind" => "participant", "id" => issued.grant.id, "name" => "Alex", "client_id" => client_id,
                              "can" => Samagotchi::Web::Viewer::PARTICIPANT_CAPABILITIES, "mode" => "pair",
                              "cap_reached" => false, "session_stopped" => false)
    expect(viewer["usage"]).to include("spent" => 0.0, "cap" => 2.0, "queued" => 1, "queue_limit" => 3)
    expect(viewer["can"]).not_to include("sessions", "prompt_history", "revise", "stop_any_turn", "steer_any_turn")
  end

  it "says what the session waits for the owner on, as their audience's fold has it" do
    expect(read(issued.token).last.dig("viewer", "waiting_for_owner")).to be_nil
    audience["state"]["waiting"] = "approval"
    expect(read(issued.token).last.dig("viewer", "waiting_for_owner")).to eq("approval")
  end

  it "keeps each turn's duration and speed of the timing, nothing else" do
    timing = read(issued.token).last["timing"]
    expect(timing["turn_records"]).to eq([{ "id" => "t0", "started_at" => "2026-11-13T10:00:00Z", "duration_ms" => 1200,
                                            "decode_tps" => 42.0, "tps_source" => "server" }])
    expect(timing["active_turn"]).to eq("id" => "live-1", "started_at" => "2026-11-13T10:01:00Z", "duration_ms" => 900)
    expect(timing["context"]).to eq("used_tokens" => 1800, "window_tokens" => 10_000)
    expect(timing.values_at("tool_records", "active_tools", "model_segments")).to eq([[], [], []])
    expect(timing.values_at("tokens", "memory_index", "side")).to eq([nil, nil, nil])
    # Never sent: cost, model, author, a cancel's reason, what the turn ran with, guardrail judgments, memory names,
    # side requests' cost.
    %w[chi_version CHI-VERSION THINKING-LEVEL llm_context CONTEXT-LAYERS toolkit TOOLKIT-LABEL 4.32 RECORD-MODEL p:other cancellation_reason JUDGMENT-ID ACTIVE-MODEL SOURCE-X 9.87 6.54 INDEX-MEMORY 3.21].each do |leak|
      expect(JSON.generate(timing)).not_to include(leak), leak
    end
  end

  it "re-reads lightly in the owner's shape: tail, timing, cards; brief as SessionAccess::Remote#show reads it" do
    snapshot["session_state_snapshot"]["thinking"] = { "level" => "max", "runs_at" => { "max" => "high" }, "why" => "failed" }
    allow(app).to receive(:bridge_get_json).with(session.id, "state").and_return(snapshot.slice("session_state_snapshot"))
    status, tail = read(issued.token, "?tail=1")
    expect(status).to eq(200)
    expect(tail.keys).to match_array(%w[tail session messages markdown_warning markdown_tip capabilities editor_url timing])
    expect(tail["messages"].map { |m| m["content"] }).to eq(["ok"])
    expect(tail["session"]["prompt_parts"]).to eq([])
    expect(tail["session"]).not_to have_key("thinking")
    expect(tail.dig("timing", "turn_records", 0).keys).to eq(%w[id started_at duration_ms decode_tps tps_source])
    expect(read(issued.token, "?timing=1").last["timing"]["turn_records"].first).not_to have_key("cost")
    expect(read(issued.token, "?cards=1").last).to eq("cards" => [])
    expect(read(issued.token, "?brief=1").last["session"].keys).to eq(%w[id title status participants])
  end

  it "never exposes a session's alias to a participant" do
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("secret-alias" => "m")
    session.model_typed = "secret-alias"
    session.save(state_dir: state_dir)

    expect(JSON.generate(read(issued.token).last)).not_to include("secret-alias", "model_alias")
    expect(JSON.generate(read(issued.token, "?brief=1").last)).not_to include("secret-alias", "model_alias")
  end

  it "never shows a participant a card, one with a url action (a sign-in) included; the owner sees it" do
    sign_in = { "type" => "card", "id" => "s1", "source" => "mcp", "title" => "Sign in to Linear", "body" => "paste line",
                "level" => "info", "in_turn" => false, "turns_since" => 0,
                "actions" => [{ "label" => "Open sign-in page", "url" => "https://linear.app/oauth?state=SIGN-IN-STATE" }] }
    snapshot["snapshot"]["cards"] = [sign_in]
    _status, owner = read(owner_token)
    expect(owner["cards"].map { |c| c["id"] }).to eq(["s1"])
    _status, body = read(issued.token)
    expect(body["cards"]).to eq([])
    expect(JSON.generate(body)).not_to include("SIGN-IN-STATE")
    expect(read(issued.token, "?cards=1").last).to eq("cards" => [])
  end

  it "makes a valid show without a worker, and with a worker whose state read fails" do
    allow(app).to receive(:bridge_get_json).with(session.id, "state").and_return(nil)
    status, body = read(issued.token)
    expect([status, body["live_read"]]).to eq([200, "ok"])

    allow(app).to receive(:worker_link).and_return(none_link)
    status, body = read(issued.token)
    expect([status, body["current_turn"], body["replay"], body["queued"], body["live_read"]]).to eq([200, nil, [], [], "none"])
    expect(body.dig("session", "bridge_up")).to be(false)
  end

  it "reads the working set (GET …/working_set) with the project's files only, relative" do
    snapshot["snapshot"]["working_set"] = {
      "items" => [{ "kind" => "file", "key" => File.join(root, "lib", "a.rb"), "state" => "live", "tokens" => 20, "ops" => ["read"],
                    "count" => 1, "first_id" => "FIRST-ID", "pinned" => false, "has_drop" => false },
                  { "kind" => "memory", "key" => "MEMORY-NAME", "state" => "live" }], "at" => 4
    }
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/working_set")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{issued.token}"
    status, _headers, chunks = app.call(env)
    expect([status, JSON.parse(chunks.join)]).to eq([200, {
      "items" => [{ "kind" => "file", "key" => "lib/a.rb", "state" => "live", "ops" => ["read"], "pinned" => false,
                    "tokens" => 20, "count" => 1 }], "at" => 4, "running" => true
    }])
  end

  it "never gives a participant the prompt parts' states (GET …/working_set): the owner's alone" do
    memories = Samagotchi::MemoryPaths.system_dir.tap { |dir| FileUtils.mkdir_p(dir) }
    File.write(File.join(memories, "style.md"), "changed since\n")
    snapshot["snapshot"]["working_set"] = { "items" => [], "at" => 4 }
    snapshot["session_state_snapshot"]["prompt_parts"] = [
      { "kind" => "preloads", "label" => "style", "chars" => 9, "tokens" => 3, "ref" => "style", "scope" => "system",
        "at" => 0, "len" => 9, "lead" => 0, "digest" => "000000000000", "head" => "0000000000000000",
        "params" => { "requested_scope" => nil, "model_key" => nil, "fallback_model_key" => nil, "project_dir" => nil,
                      "system_dir" => memories } }
    ]
    answers = [owner_token, issued.token].map do |bearer|
      env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/working_set")
      env["HTTP_HOST"] = "#{lan_ip}:4567"
      env["REMOTE_ADDR"] = "192.168.1.20"
      env["HTTP_AUTHORIZATION"] = "Bearer #{bearer}"
      _status, _headers, chunks = app.call(env)
      JSON.parse(chunks.join)
    end
    expect(answers.first["parts"]).to eq([{ "key" => "preloads:style@system", "state" => "stale" }])
    expect(answers.last).not_to have_key("parts")
  end

  # A participant's link opens index.html stamped with these.
  it "stamps the main page's <body> for a participant with nothing of the owner's machine" do
    session.working_directory = File.join(root, "secret-project")
    session.save(state_dir: state_dir)
    env = Rack::MockRequest.env_for("/?dir=#{root}&from=#{root}")
    env[described_class::PRINCIPAL_ENV] = Samagotchi::Web::Principal.new(kind: :participant, grant: issued.grant)
    attrs = app.send(:index_data_attributes, Rack::Request.new(env))
    keys = attrs.scan(/data-([a-z-]+)=/).flatten
    # working-set: web.working_set (on by default), the owner's setting, not theirs to read.
    expect(keys).to contain_exactly("version", "session", "session-title", "annotate-presets", "viewer-kind", "viewer-can",
                                    "working-set")
    expect(attrs).to include(%(data-session="#{session.id}"), %(data-session-title="plan review"), %(data-viewer-kind="participant"))
    expect(attrs).not_to include(root, Dir.home, "secret-project")
  end

  # web.stage_collapsed: the owner's default for every stage, a layout choice, theirs too.
  it "stamps a participant's <body> with the stage's fold default only when it is on" do
    env = Rack::MockRequest.env_for("/")
    env[described_class::PRINCIPAL_ENV] = Samagotchi::Web::Principal.new(kind: :participant, grant: issued.grant)
    folded = described_class.new(state_dir: state_dir, bridge_wait_timeout: 0, grants: grants, stage_collapsed: true,
                                 lan: { ip: lan_ip, token: owner_token })
    expect(folded.send(:index_data_attributes, Rack::Request.new(env))).to include(' data-stage-collapsed="1"')
    expect(app.send(:index_data_attributes, Rack::Request.new(env))).not_to include("data-stage-collapsed")
  end

  it "is refused an item's timeline (GET …/working_set/item: owner only, no peek or reader)" do
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/working_set/item?kind=file&key=#{File.join(root, "a.rb")}")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{issued.token}"
    status, _headers, _chunks = app.call(env)
    expect(status).to eq(403)
  end

  it "redacts the working set's file names as the stream does (GET …/working_set)" do
    leaky = "notes-sk-ant-abcdefghijklmnopqrstuvwx.md"
    snapshot["snapshot"]["working_set"] = {
      "items" => [{ "kind" => "file", "key" => File.join(root, leaky), "state" => "live", "ops" => ["read"], "count" => 1 }], "at" => 2
    }
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/working_set")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{issued.token}"
    status, _headers, chunks = app.call(env)
    body = chunks.join
    expect(status).to eq(200)
    expect(body).not_to include("sk-ant-abcdefghijklmnop")
    expect(JSON.parse(body).dig("items", 0, "key")).to include(Samagotchi::Redact::MARK)
  end

  it "leaves the owner's show as it was: no client id on the owner's viewer" do
    expect(read(owner_token).last["viewer"]).to eq("kind" => "owner", "id" => nil, "name" => nil,
                                                   "can" => Samagotchi::Web::Viewer::CAPABILITIES)
  end

  # The bundles' participant_bar panels (panels:): only those whose
  # visible_to their role holds (Roles::BUNDLE: a participant holds
  # participants.view).
  describe "their bar's panels" do
    around { |example| with_config_home(File.join(root, "config")) { example.run } }

    before do
      source = File.join(root, "src-participants")
      FileUtils.mkdir_p(source)
      File.write(File.join(source, "manifest.yml"), YAML.dump(
        "name" => "participants", "version" => "1.0.0", "scope" => "system", "files" => {},
        "panels" => [{ "name" => "share", "slot" => "session_bar", "label" => "participants", "view" => "/participants" },
                     { "name" => "rules", "slot" => "participant_bar", "visible_to" => "participants.view",
                       "blocks" => [{ "text" => "chi acts under the **owner's** rules" }] }]
      ))
      # Not chi's copy of participants (a shipped name): forced, as --force would.
      Samagotchi::MemoryBundle::Installer.new(source: source, name: "participants", scope: "system", strict: true, force: true).run
    end

    it "gives a role that holds visible_to the participant_bar panels, the text plain; never a session_bar one" do
      expect(read(issued.token).last["panels"]).to eq([
        { "key" => "panel:participants/rules", "bundle" => "participants", "name" => "rules", "slot" => "participant_bar",
          "label" => nil, "title" => nil, "blocks" => [{ "type" => "text", "text" => "chi acts under the **owner's** rules" }] }
      ])
    end

    it "gives a role that doesn't hold it none" do
      stub_const("Samagotchi::Web::Roles::BUNDLE", {}.freeze)
      expect(read(issued.token).last["panels"]).to eq([])
    end

    it "gives none of a bundle that is out of the session" do
      stub_const("Samagotchi::Web::Roles::BUNDLE", { participant: %w[participants.view house.view] }.freeze)
      source = File.join(root, "src-house")
      FileUtils.mkdir_p(source)
      code = "class Plugin\n  def register(chi) = nil\nend\n"
      File.write(File.join(source, "plugin.rb"), code)
      File.write(File.join(source, "manifest.yml"), YAML.dump(
        "name" => "house", "version" => "1.0.0", "scope" => "system", "files" => {},
        "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(code)}" },
        "panels" => [{ "name" => "rules", "slot" => "participant_bar", "visible_to" => "house.view", "blocks" => [{ "text" => "hi" }] }]
      ))
      Samagotchi::MemoryBundle::Installer.new(source: source, name: "house", scope: "system", strict: true).run
      bundles = -> { read(issued.token).last["panels"].map { |row| row["bundle"] } }
      expect(bundles.call).to eq(%w[house participants])

      session.bundles_out = ["house"]
      session.save(state_dir: state_dir)
      expect(bundles.call).to eq(%w[participants])
      expect(read(issued.token).last["out_bundles"]).to eq([])
    end

    it "gives a request with no grant no show at all, so no panels" do
      stub_const("Samagotchi::Web::Roles::BUNDLE", { participant: %w[participants.view] }.freeze)
      status, body = read("chp_not-a-grant-token-at-all")
      expect(status).not_to eq(200)
      expect(body).not_to have_key("panels")
    end
  end

  # participants 0.2.0 (0.205.0's: its panels: has the participants block)
  # until chi update: its panels read as none, so a participant's bar loses
  # its line and the show is otherwise as it was.
  describe "an installed participants 0.2.0" do
    around { |example| with_config_home(File.join(root, "config")) { example.run } }

    before { install_old_participants!(root) }

    it "gives a participant's show no bar line, and the show still reads" do
      status, body = read(issued.token)
      expect(status).to eq(200)
      expect(body["panels"]).to eq([])
    end
  end
end
