# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/engine"
require "support/test_backend"
require "samagotchi/reply_wait"

RSpec.describe "list_sessions, send_note and the delegate tools on a tool host" do
  # A reply's session left running in the fixture never gets the worker's
  # save that ReplyWait.settled waits up to SETTLE_SECONDS (1 s) for: 0.1 s
  # here, but in an example about that wait (:real_settle).
  before { |example| stub_const("Samagotchi::ReplyWait::SETTLE_SECONDS", 0.1) unless example.metadata[:real_settle] }

  let(:tmpdir) { Dir.mktmpdir("kernel-peers") }
  let(:me) { Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/me").tap { |s| s.save(state_dir: tmpdir) } }
  # test_run: false, or CI=1 marks it a test run, which list_sessions leaves out.
  let(:other) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/other", test_run: false)
                       .tap { |s| s.save(state_dir: tmpdir) }
  end

  after { FileUtils.rm_rf(tmpdir) }

  it "dispatches send_note with its peers, and labels the activity" do
    tool_host = test_tool_host(peers: Samagotchi::Tools::Peers.new(session_id: me.id, cwd: "/work/me", state_dir: tmpdir))

    result = tool_host.dispatch_tool_call(name: "send_note", content: "api moved", session: other.id[0, 8])

    expect(result[:output]).to start_with("[send_note]\nQueued a note for session #{other.id[0, 8]}")
    expect(result[:activity]).to include(action: "sending a note", tool: "send_note", status: "ok")
    expect(result[:activity][:params]).to eq("session=#{other.id[0, 8].inspect} text=\"api moved\"")
    sent_on = tool_host.dispatch_tool_call(name: "forward", session: other.id[0, 8], message: "previous")
    expect(sent_on[:output]).to include("Error: forward sends your user's own message, and this turn has none")
    expect(sent_on[:activity]).to include(action: "forwarding your message",
                                          params: "session=#{other.id[0, 8].inspect} message=\"previous\"")
    listed = tool_host.dispatch_tool_call(name: "list_sessions", content: "")
    expect(listed[:output]).to include(other.id[0, 8])
    expect(listed[:activity]).to include(action: "listing sessions")
  end

  it "dispatches delegate and delegate_result with its peers, and labels the activity" do
    tool_host = test_tool_host(peers: Samagotchi::Tools::Peers.new(session_id: me.id, cwd: "/work/me", state_dir: tmpdir))
    allow(Process).to receive(:spawn).and_return(12_345)
    allow(Process).to receive(:detach)

    started = tool_host.dispatch_tool_call(name: "delegate", content: "count the specs", model: nil, session: nil, wait: "false", timeout: nil)

    expect(started[:output]).to start_with("[delegate]\nsession: ")
    expect(started[:output]).to include("status: running\nStarted a delegate session")
    expect(started[:activity]).to include(action: "delegating", tool: "delegate", status: "ok")
    expect(started[:activity][:params]).to eq("task=\"count the specs\" wait=\"false\"")

    child_id = started[:output][/session: (\S+)/, 1]
    # The child's first turn's reply, named by its id as its worker names it.
    first_turn = Samagotchi::Session.load(child_id, state_dir: tmpdir).first_turn_id
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child_id, state_dir: tmpdir), "42",
                                          enqueued_id: first_turn)
    waited = tool_host.dispatch_tool_call(name: "delegate_result", content: "", session: child_id[0, 8], timeout: "5")
    expect(waited[:output]).to eq("[delegate_result]\nsession: #{child_id}\nstatus: answered\n---\n42")
    expect(waited[:activity]).to include(action: "waiting for a delegate", params: "session=#{child_id[0, 8].inspect}")
  end

  it "Engine tells its tool host which session it runs and where sessions live" do
    engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client), profile: "gemma4")
    engine.guardrail_state_dir = tmpdir
    engine.session = me

    peers = engine_tool_host(engine).services.peers

    expect([peers.session_id, peers.cwd, peers.state_dir]).to eq([me.id, "/work/me", tmpdir])
  end

  it "the Engine's peers see the running turn's cancel, so a waiting tool can return" do
    engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client), profile: "gemma4")
    peers = engine_tool_host(engine).services.peers
    expect(peers.cancelled?).to be(false)

    ctrl = Samagotchi::CancellationController.new
    engine.turn_state.begin!(controller: ctrl, sink: nil)
    expect(peers.cancelled?).to be(false)
    ctrl.cancel!
    expect(peers.cancelled?).to be(true)

    plain = Samagotchi::Tools::Peers.new(session_id: me.id, cwd: "/work/me", state_dir: tmpdir)
    expect(plain.cancelled?).to be(false)
    flag = false
    lazy = Samagotchi::Tools::Peers.new(session_id: me.id, cwd: "/work/me", state_dir: tmpdir, cancelled: -> { flag })
    expect(lazy.cancelled?).to be(false)
    flag = true
    expect(lazy.cancelled?).to be(true)
  end
end
