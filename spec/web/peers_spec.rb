# frozen_string_literal: true

require "spec_helper"
require "socket"
require "tmpdir"
require "json"
require "rack/mock"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/worker_link"
require "samagotchi/archive_store"
require "samagotchi/peer_mailbox"
require "samagotchi/peer_outbox"
require "samagotchi/peer_presence"
require_relative "../support/transition_holder"

# chi web's …/peers routes: the peers model from the two stores (no
# worker), a message's text, Unpair, and the remote's pair and say (the
# say's wait on the server). All the owner's.
RSpec.describe Samagotchi::Web::App, "peers" do
  include TransitionHolder

  let(:tmpdir) { Dir.mktmpdir("web-peers") }
  let(:state_dir) { File.join(tmpdir, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: tmpdir).tap do |s|
      s.messages = [{ role: "user", content: "hi" }]
      s.save(state_dir: state_dir)
    end
  end
  let(:app) { described_class.new(state_dir: state_dir, session_class: Samagotchi::Session, bridge_wait_timeout: 0) }
  let(:base) { "/api/sessions/#{session.id}/peers" }

  before do
    allow(Samagotchi::WorkerLink).to receive(:live_features).and_return([Samagotchi::PeerMailbox::FEATURE])
  end

  after { FileUtils.rm_rf(tmpdir) }

  def call(path, method: "GET", body: nil)
    env = Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1", method: method,
                                          input: body && JSON.generate(body), "CONTENT_TYPE" => "application/json")
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.to_a.join)]
  end

  def post_message(text, **fields)
    Samagotchi::PeerMailbox.post(session.id, "claude", text: text, summary: fields[:summary], wake: fields.fetch(:wake, true),
                                                       re: fields[:re], state_dir: state_dir)
  end

  def receipts(peers)
    path = Samagotchi::PeerReceipts.path(session.id, state_dir: state_dir)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate("peers" => peers))
  end

  it "says it has chi peer in /api/info's features" do
    expect(call("/api/info").last["features"]).to include(Samagotchi::PeerMailbox::FEATURE)
  end

  describe "GET …/peers" do
    it "gives a peer this session waits for its row with waiting: {until}; a stale wait isn't one, and stays" do
      at = Time.now.utc - 120
      Samagotchi::PeerPresence.wait!("claude", session: session.id, project: "p", app: "Claude Code", state_dir: state_dir,
                                                                                                     now: at)
      Samagotchi::PeerPresence.wait!("codex", session: session.id, project: "p", state_dir: state_dir, now: at - 700)

      status, body = call(base)

      expect(status).to eq(200)
      expect(body["peers"]).to eq([{ "name" => "claude", "label" => "Claude", "paired_at" => nil, "from" => nil,
                                     "address" => nil, "can_send" => false, "messages" => [], "exchanges" => [],
                                     "waiting" => { "until" => (at + 600).iso8601 }, "app" => "Claude Code" }])
      expect(Samagotchi::PeerPresence.waiting("codex", session.id, state_dir: state_dir)).not_to be_nil
    end

    it "Unpair (the waiting chip's Cancel) ends the wait, and says so" do
      Samagotchi::PeerPresence.wait!("claude", session: session.id, project: "p", state_dir: state_dir)

      expect(call(base + "/claude", method: "DELETE")).to eq([200, { "unpaired" => false, "waited" => true }])
      expect(Samagotchi::PeerPresence.waiting("claude", session.id, state_dir: state_dir)).to be_nil
    end

    it "says a paired Claude whose inbox socket is there isn't ended, and a Codex (a thread id) never is" do
      dir = Dir.mktmpdir("ps", "/tmp")
      server = UNIXServer.new(File.join(dir, "c.sock"))
      Samagotchi::PeerMailbox.pair(session.id, "claude", address: File.join(dir, "c.sock"), from: "c", state_dir: state_dir)
      Samagotchi::PeerMailbox.pair(session.id, "codex", address: "0199a1b2-0000-7000-8000-000000000001", from: "x",
                                                        state_dir: state_dir)

      ended = call(base).last["peers"].to_h { |row| [row["name"], row["ended"]] }
      expect(ended).to eq("claude" => false, "codex" => false)
    ensure
      server&.close
      FileUtils.rm_rf(dir) if dir
    end

    it "gives each mailbox peer its link, its newest messages with their receipts, and its answers as exchanges" do
      Samagotchi::PeerMailbox.pair(session.id, "claude", address: "/tmp/c.sock", from: "claude-code", state_dir: state_dir)
      Samagotchi::PeerExchanges.append(session.id, { t: "sent", peer: "claude", id: "s-a", kind: "validate", title: "plan",
                                                     by: "model" }, state_dir: state_dir)
      post_message("private answer", summary: "VERDICT OK", re: "s-a")
      post_message("second", summary: "more", wake: false)
      receipts("claude" => { "box" => "a1b2c3", "taken" => 2, "receipts" => [
        { "serial" => 1, "state" => "ended", "outcome" => "completed", "turn" => "t1", "at" => "x" },
        { "serial" => 2, "state" => "held", "reason" => "peer_turns", "at" => "x" }
      ] })

      status, body = call(base)
      expect(status).to eq(200)
      peer = body["peers"].find { |row| row["name"] == "claude" }
      expect(peer).to include("label" => "Claude", "from" => "claude-code", "address" => "/tmp/c.sock", "can_send" => false,
                              "ended" => true) # /tmp/c.sock is no socket: that Claude is gone, chi can't send
      expect(peer.keys).not_to include("inbox", "outbox")
      expect(peer["paired_at"]).to match(/\A\d{4}-/)
      expect(peer["messages"].map { |m| [m["serial"], m.dig("receipt", "state"), m["words"]] })
        .to eq([[2, "held", "held · peer turns"], [1, "ended", "completed"]])
      expect(peer["exchanges"].find { |row| row["id"] == "s-a" }).to include("state" => "answered",
                                                                             "answer" => include("serial" => 1, "verdict" => "OK"))
      expect(JSON.generate(body)).not_to include("private answer")
    end

    it "lists a peer that is not paired but has messages, can_send false" do
      post_message("hi")
      peer = call(base).last["peers"].first
      expect(peer).to include("name" => "claude", "paired_at" => nil, "can_send" => false)
      expect(peer["messages"].size).to eq(1)
    end

    it "lists a peer from the exchange log when its mailbox has no folder" do
      Samagotchi::PeerExchanges.append(session.id, { t: "sent", peer: "claude", id: "s-old", kind: "validate",
                                                     title: "old plan", by: "model" }, state_dir: state_dir)
      Samagotchi::PeerExchanges.append(session.id, { t: "answer", peer: "claude", re: "s-old", serial: 4,
                                                     summary: "old plan: VERDICT OK" }, state_dir: state_dir)

      status, body = call(base)

      expect(status).to eq(200)
      expect(body["peers"]).to include(include("name" => "claude", "paired_at" => nil,
                                               "exchanges" => include(include("id" => "s-old", "state" => "answered"))))
    end

    it "marks Vibe sends held in its outbox, clears the mark on delivery, and leaves Claude exchanges unchanged" do
      address = "vibe-session"
      vibe_send = Samagotchi::PeerOutbox.add(session.id, "vibe", address: address, ref: "s-vibe",
                                                                          kind: "validate", title: "plan", text: "hello",
                                                                          state_dir: state_dir)
      Samagotchi::PeerExchanges.append(session.id, { t: "sent", peer: "vibe", id: "s-vibe", kind: "validate",
                                                     title: "plan", by: "model" }, state_dir: state_dir)
      Samagotchi::PeerExchanges.append(session.id, { t: "sent", peer: "claude", id: "s-claude", kind: "validate",
                                                     title: "plan", by: "model" }, state_dir: state_dir)

      peers = call(base).last["peers"].to_h { |row| [row["name"], row] }
      expect(peers.fetch("vibe")).to include("held_count" => 1)
      expect(peers.fetch("vibe")["exchanges"].find { |exchange| exchange["id"] == "s-vibe" }).to include("held" => true)
      expect(peers.fetch("claude")).not_to have_key("held_count")
      expect(peers.fetch("claude")["exchanges"].find { |exchange| exchange["id"] == "s-claude" }).not_to have_key("held")

      Samagotchi::PeerOutbox.offer(session.id, "vibe", [vibe_send], turn_id: "turn-1", via: "start",
                                                                  address: address, state_dir: state_dir)
      Samagotchi::PeerOutbox.confirm(session.id, "vibe", turn_id: "turn-1", address: address, state_dir: state_dir)

      delivered_peer = call(base).last["peers"].find { |row| row["name"] == "vibe" }
      delivered = delivered_peer["exchanges"].find { |exchange| exchange["id"] == "s-vibe" }
      expect(delivered_peer).not_to have_key("held_count")
      expect(delivered).not_to have_key("held")
    end

    it "lists no row for a context source named like an older bundle's outbox: peers are the mailbox's" do
      own = Samagotchi::ContextSources.session_location(session.id, state_dir: state_dir)
      own.add(Samagotchi::ContextSources::Source.new(name: "codex-outbox", cmd: nil, every_seconds: nil, why: nil, hint: nil,
                                                     scope: "session", added_by: "cli", created_at: nil))
      expect(call(base).last["peers"]).to eq([])
    end
  end

  describe "GET …/peers/NAME/messages/SERIAL" do
    it "gives one message's text and its receipt" do
      post_message("the text", summary: "s")
      status, body = call("#{base}/claude/messages/1")
      expect(status).to eq(200)
      expect(body).to include("serial" => 1, "text" => "the text", "summary" => "s", "receipt" => nil)
    end

    it "answers 404 for none and 400 for a bad name" do
      expect(call("#{base}/claude/messages/9")).to eq([404, { "error" => "no_message", "detail" => "no message 9 from claude" }])
      expect(call("#{base}/Claude/messages/1").first).to eq(400)
    end
  end

  describe "DELETE …/peers/NAME" do
    it "unpairs, keeping the messages; a second time says there was none" do
      Samagotchi::PeerMailbox.pair(session.id, "claude", address: nil, from: nil, state_dir: state_dir)
      post_message("kept")
      expect(call("#{base}/claude", method: "DELETE")).to eq([200, { "unpaired" => true }])
      expect(Samagotchi::PeerMailbox.link(session.id, "claude", state_dir: state_dir)).to be_nil
      expect(Samagotchi::PeerMailbox.serials(session.id, "claude", state_dir: state_dir)).to eq([1])
      expect(call("#{base}/claude", method: "DELETE")).to eq([200, { "unpaired" => false }])
    end
  end

  describe "POST …/peers/NAME/pair" do
    it "pairs" do
      status, body = call("#{base}/claude/pair", method: "POST", body: { address: "/tmp/s", from: "ssh" })
      expect(status).to eq(200)
      expect(body).to include("status" => "paired", "link" => include("peer" => "claude", "address" => "/tmp/s", "from" => "ssh"))
    end

    it "refuses an old worker (409); a continued session's pair goes to the chain's live link, named" do
      allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(["restart"])
      expect(call("#{base}/claude/pair", method: "POST", body: {})).to match([409, include("status" => "old_worker")])

      allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(nil)
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      successor = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir,
                                                  continues: session.id).tap { |s| s.save(state_dir: state_dir) }
      expect(call("#{base}/claude/pair", method: "POST", body: { address: "/tmp/s" }))
        .to match([200, include("status" => "paired", "forwarded_to" => successor.id)])
      expect(Samagotchi::PeerMailbox.link(successor.id, "claude", state_dir: state_dir).address).to eq("/tmp/s")
      expect(Samagotchi::PeerMailbox.link(session.id, "claude", state_dir: state_dir)).to be_nil
    end

    it "answers 404 for no session" do
      expect(call("/api/sessions/11111111-2222-3333-4444-555555555555/peers/claude/pair", method: "POST", body: {}).first).to eq(404)
    end
  end

  describe "POST …/peers/NAME/say" do
    before { Samagotchi::PeerMailbox.pair(session.id, "claude", address: nil, from: nil, state_dir: state_dir) }

    it "writes the message and waits on the server for the receipt, answering the finished line" do
      allow_any_instance_of(Samagotchi::SessionAccess::Local).to receive(:sleep) do
        receipts("claude" => { "box" => "a1b2c3", "taken" => 1, "receipts" => [{ "serial" => 1, "state" => "woke", "turn" => "t", "at" => "x" }] })
      end
      status, body = call("#{base}/claude/say", method: "POST", body: { text: "hi", summary: "s", wake: true, re: "s-1", wait: 8 })
      expect(status).to eq(200)
      expect(body).to include("status" => "received", "serial" => 1, "line" => "#1 received · woke chi")
      expect(Samagotchi::PeerMailbox.message(session.id, "claude", 1, state_dir: state_dir).re).to eq("s-1")
    end

    it "refuses with 409 and the PeerSay; a bad text is 400" do
      Samagotchi::PeerMailbox.unpair(session.id, "claude", state_dir: state_dir)
      expect(call("#{base}/claude/say", method: "POST", body: { text: "hi", wake: true }))
        .to match([409, include("status" => "not_paired", "line" => "not paired: run the pair script")])
      expect(call("#{base}/claude/say", method: "POST", body: { text: "", wake: true }).first).to eq(400)
      expect(call("#{base}/claude/say", method: "POST", body: { text: "hi", wake: true, wait: 99 }).first).to eq(400)
    end

    it "refuses a say and a pair while another change holds the session's transition lock: 409 busy, with a detail" do
      busy = "this session is busy with another change; try again in a moment"
      said, paired = holding_transition(session.id, state_dir: state_dir) do
        [call("#{base}/claude/say", method: "POST", body: { text: "hi", wake: true }),
         call("#{base}/codex/pair", method: "POST", body: {})]
      end

      expect(said).to match([409, include("status" => "busy", "line" => busy, "detail" => busy)])
      expect(paired).to eq([409, { "status" => "busy", "detail" => busy }])
      expect(Samagotchi::PeerMailbox.serials(session.id, "claude", state_dir: state_dir)).to be_empty
      expect(Samagotchi::PeerMailbox.link(session.id, "codex", state_dir: state_dir)).to be_nil
    end
  end
end
