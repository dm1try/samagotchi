# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/test_kernel"

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/bridge_client"
require "support/bridge_parts"
require "support/edit_cases"

# GET and POST /session/:id/edits (messages-edit P4a): the list, a dry run
# answered at once, a change queued as POST /command queues ("/edits apply
# JSON", its JSON in no event), the sender check before anything is
# queued, and the secret every route asks for.
RSpec.describe Samagotchi::Bridge::EditsRoute do
  include BridgeParts

  let(:state_dir) { Dir.mktmpdir("bridge-edits") }
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: state_dir).tap do |made|
      made.messages = EditCases.chat_entries(EditCases.base_history)
    end
  end
  let(:queued) { [] }
  let(:events) { [] }
  let(:client) do
    Samagotchi::BridgeClient.new(session_id: "s1", port: @sidecar["port"], secret: @sidecar["secret"], read_timeout: 5)
  end

  before do
    WebMock.allow_net_connect! if defined?(WebMock)
    engine.session = session
    engine.event_log.subscribe(observer: ->(event) { events << event })
    on_command = lambda do |command|
      queued << command
      :loop
    end
    @bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: "s1",
                                     heartbeat_interval: 0.2, on_command: on_command)
    @bridge.start
    @sidecar = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir("s1", state_dir: state_dir), "bridge.json")))
  end

  after do
    @bridge.stop
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.remove_entry(state_dir)
  end

  def post(body, client_id: "web:tab1") = client.post_edits(body, client_id: client_id)

  def drop_body(dry_run: false) = { "ops" => [{ "op" => "drop", "refs" => ["step:t2"] }], "note" => "dup", "dry_run" => dry_run }

  it "names its feature in the sidecar" do
    expect(@sidecar["features"]).to include("llm_context_edits")
  end

  it "answers the list of the session's edits" do
    request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t2"])], note: "x")
    made = Samagotchi::LLMContextBatch.call(session.messages, request, actor: "user")

    status, body = client.get("edits")

    expect(status).to eq(200)
    expect(body).to include("v" => 1, "strategy" => "none", "count" => 1)
    expect(body["turns"].first["edits"].first).to include("id" => made.batch_id, "who" => "the user", "what" => "1 output")
    expect(body["turns"].first["edits"].first).not_to have_key("restore_cost")
  end

  it "gives each edit what its restore costs at the session's model's price" do
    request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t2"])], note: "x")
    Samagotchi::LLMContextBatch.call(session.messages, request, actor: "user")
    price = Samagotchi::ModelPrice.new(input: 3_000_000.0, cache_read: 0.0, cache_write: 0.0, output: 0.0)
    allow(engine).to receive(:cache_restart_price).and_return(price)

    edit = client.get("edits").last["turns"].first["edits"].first

    tokens = edit["restore_tail_tokens"]
    expect(edit["restore_cost"]).to eq(Samagotchi::CacheConfirm.money(tokens, price)).and start_with("≈$")
  end

  # Mid-turn the list is the running turn's view (EventFanout#turn_view,
  # as working_set/item reads it), not the stored messages: the agent's
  # forget that waits for the turn's end is listed as waiting.
  it "answers the running turn's list mid-turn, its waiting forget in it" do
    running = Marshal.load(Marshal.dump(session.messages))
    request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: ["t3"])], note: "seen")
    forget = Samagotchi::LLMContextBatch.call(running, request, actor: "model")
    view = Samagotchi::EventFanout::TurnView.new(turn_id: "turn-1", conversation: running, at: running.size,
                                                 strategy: %i[stale forget], cwd: state_dir)
    allow(engine.instance_variable_get(:@event_fanout)).to receive(:turn_view).and_return(view)

    status, body = client.get("edits")

    expect(status).to eq(200)
    expect(body).to include("strategy" => "stale,forget", "count" => 0)
    expect(body["waiting"].map { |edit| edit.values_at("id", "who", "waiting") }).to eq([[forget.batch_id, "the agent", true]])
    expect(session.messages.none? { |entry| entry[:edits] }).to be(true)
  end

  it "answers a dry run at once, with its cost, storing and queuing nothing" do
    before = Marshal.load(Marshal.dump(session.messages))

    reply = post(drop_body(dry_run: true))

    expect(reply.status).to eq(200)
    expect(reply.json).to include("dry_run" => true, "stored" => ["step:t2"], "what" => "1 step", "refused" => [])
    expect(reply.json["cost"]).to start_with("Frees about ")
    expect(session.messages).to eq(before)
    expect(queued).to eq([])
  end

  it "queues a change as /edits apply, answered as POST /command answers, its JSON in no event" do
    reply = post(drop_body)

    expect(reply.status).to eq(202)
    expect(reply.json).to include("status" => "accepted", "session_id" => "s1")
    expect(queued.size).to eq(1)
    command = queued.first
    expect(command.command_id).to eq(reply.json["command_id"])
    expect(command.line).to eq("/edits …")
    expect(JSON.parse(command.run_line.delete_prefix("/edits apply "))).to eq(
      "ops" => [{ "op" => "drop", "refs" => ["step:t2"] }], "note" => "dup"
    )
    shown = events.find { |event| event[:type] == :command_queued }
    expect(shown).to include(line: "/edits …", client_id: "web:tab1")
    expect(JSON.generate(events)).not_to include("step:t2")
  end

  it "refuses an agent's change before anything is queued, in its own words" do
    reply = post(drop_body, client_id: "agent:claude")

    expect(reply.status).to eq(403)
    expect(reply.json).to include("error" => "command_not_permitted",
                                  "detail" => Samagotchi::LLMContextBatch::Refused.text(:agent_line))
    expect(post(drop_body(dry_run: true), client_id: "cli:answer").status).to eq(403)
    expect(queued).to eq([])
  end

  it "refuses a sender that may send no session command, as POST /command does" do
    reply = post(drop_body, client_id: "participant:abc")

    expect(reply.status).to eq(403)
    expect(reply.json["detail"]).to eq(Samagotchi::CommandIntake::COMMAND_REFUSED)
    expect(queued).to eq([])
  end

  it "answers 400 for a body that isn't an edits request, or names no sender" do
    reply = post({ "ops" => [{ "op" => "forget", "refs" => ["t1"] }] })
    expect(reply.status).to eq(400)
    expect(reply.json).to include("error" => "invalid_request", "detail" => "not an edits request (op: one of drop, replace, restore)")
    expect(post(drop_body, client_id: "").status).to eq(400)
    expect(queued).to eq([])
  end

  # The same line as a message (POST /turn): a person's runs as the
  # command, its JSON hidden; from a sender that may send no command it is
  # refused, never a prompt with the JSON in the history.
  it "takes /edits apply sent as a message as the command, or refuses it; never a prompt" do
    line = "/edits apply #{JSON.generate(ops: [{ op: "drop", refs: ["t1"] }], note: "MARKER5")}"
    turn = ->(client_id) { client.post_turn(prompt: line, client_id: client_id) }

    expect(turn.call("web:tab1").status).to eq(202)
    expect(queued.map(&:line)).to eq(["/edits …"])

    reply = turn.call("delegate:abcd1234")
    expect(reply.status).to eq(400)
    expect(reply.json).to include("error" => "private_command",
                                  "detail" => "/edits runs only as a command: send it alone, without images")
    expect(queued.size).to eq(1)
    input = File.join(Samagotchi::Session.session_dir("s1", state_dir: state_dir), Samagotchi::SessionInbox::INPUT_DIR)
    expect(Dir.glob(File.join(input, "*"))).to eq([])
    expect(JSON.generate(events)).not_to include("MARKER5")
  end

  it "answers no route without the secret" do
    stranger = Samagotchi::BridgeClient.new(session_id: "s1", port: @sidecar["port"], secret: "nope", read_timeout: 5)

    expect(stranger.get("edits").first).to eq(403)
    expect(stranger.post_edits(drop_body, client_id: "web:tab1").status).to eq(403)
    expect(queued).to eq([])
  end
end
