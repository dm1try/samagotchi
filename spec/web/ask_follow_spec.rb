# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/owner_lock"
require "samagotchi/bridge_client"
require "samagotchi/forwarded_turn"
require "samagotchi/interrupted_turn"
require "samagotchi/last_turn"

# The answer that follows a forwarded message (Web::AskFollow): a hub session
# passed the user's message on to the session of the folder "shop", and the
# client that waits for the hub's turn gets that session's turn to wait for.
# The worker is a double of SessionManager.deliver_turn that does what the
# hub's turn would: the record of the forward, then its reply.
RSpec.describe Samagotchi::Web::App, "following a forwarded message" do
  around do |example|
    Dir.mktmpdir("web-follow") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    ensure
      @locks&.each(&:release)
    end
  end

  let(:state_dir) { File.join(@tmp, "state").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:app) do
    described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0, wait_poll_interval: 0.01)
  end
  let(:hub) { make("hub") }
  let(:shop) { make("shop") }
  let(:key) { Samagotchi::SessionInbox.enqueued_id_for("ask:r1") }
  let(:body) { { prompt: "gross price of 3 lamps?", reply_for: "voice", request_id: "r1" } }
  let(:deliveries) { [] }
  let(:token_module) { Samagotchi::SessionAccess::Exchange::Token }
  let(:question) { { id: "q1", question: "Gross or net prices?", options: %w[gross net] } }
  let(:today) { %w[status text file outcome limit error_kind retryable cancel_reason stopped_by kept_steps turn_id origin question parent_strategy] }
  # What the hub's model says after a forward: too long, and wrong for a
  # client that waits for the answer itself.
  let(:hub_words) { "Your question went to the shop session, which starts a turn now. Go on there for the answer." }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  def call(path, method: "POST", body: nil)
    env = Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1", method: method, input: body.nil? ? nil : JSON.generate(body))
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.to_a.join)]
  end

  def ask(id, body) = call("/api/sessions/#{id}/ask", body: body)
  def wait(answer, **more) = call("/api/sessions/#{answer["session_id"]}/wait", body: { token: answer["token"], timeout: 0.1, **more }).last

  def make(name, **fields)
    root = File.join(@tmp, name)
    FileUtils.mkdir_p(File.join(root, ".git"))
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      fields.each { |field, value| s.public_send(:"#{field}=", value) }
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(dir_of(s))
    end
  end

  def dir_of(session) = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
  def reply(session, turn, text) = Samagotchi::SessionInbox.write_output(dir_of(session), text, enqueued_id: turn)
  def forwarded(from, turn, to, to_turn) = Samagotchi::ForwardedTurn.record(dir_of(from), turn, to: to.id, to_turn: to_turn)
  def last_turn(turn, **fields) = Samagotchi::LastTurn.new(enqueued_id: turn, ended_at: Time.now.iso8601(3), **fields)

  def own(session)
    (@locks ||= []) << Samagotchi::OwnerLock.acquire(dir_of(session), kind: "worker")
  end

  def update(session, **fields)
    Samagotchi::Session.load(session.id, state_dir: state_dir).tap do |s|
      fields.each { |field, value| s.public_send(:"#{field}=", value) }
    end.save(state_dir: state_dir)
  end

  # A worker runs +turn+ in the session now.
  def runs(session, turn, **)
    own(session)
    update(session, status: "running",
                    interrupted_turn: Samagotchi::InterruptedTurn.new(id: "x", started_at: Time.now.iso8601, at: Time.now.iso8601, iteration: 1, enqueued_id: turn), **)
  end

  # Each message delivered runs as its turn: the block does what the turn did.
  def worker
    allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |id, **options|
      turn = options[:enqueued_id] || "t#{deliveries.size + 1}"
      deliveries << [id, turn]
      yield id, turn
      Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge, ack: { "enqueued_id" => turn })
    end
  end

  # The hub's turn forwards to shop's turn s1 and says +text+.
  def hub_forwards(text = hub_words)
    worker do |_id, turn|
      forwarded(hub, turn, shop, "s1")
      text ? reply(hub, turn, text) : update(hub, last_turn: last_turn(turn, outcome: "completed"))
    end
  end

  def followed
    hub_forwards
    ask(hub.id, body).last
  end

  it "says where the message went, not the forwarding turn's words, with the token of the turn that runs the message" do
    hub_forwards
    status, answer = ask(hub.id, body)

    expect(status).to eq(200)
    expect(answer).to include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id, "forwarded_from" => hub.id,
                              "turn_id" => "s1", "request_id" => "r1")
    expect(answer.keys).to contain_exactly(*today, "session_id", "forwarded_from", "token", "request_id")
    id, target = token_module.load(answer["token"])
    expect([id, target.turn, target.queued]).to eq([shop.id, "s1", true])
    expect(token_module.reply_for(answer["token"])).to eq(Samagotchi::ReplyFor.parse("voice"))

    reply(shop, "s1", "Three lamps are **90** euros.")
    expect(wait(answer)).to include("status" => "done", "text" => "From shop: Three lamps are 90 euros.", "session_id" => shop.id)
  end

  it "says the same when the forwarding turn left no text, failed or was stopped" do
    hub_forwards(nil)
    expect(ask(hub.id, body).last).to include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id)

    worker do |_id, turn|
      forwarded(hub, turn, shop, "s1")
      update(hub, last_turn: last_turn(turn, outcome: "failed"), messages: [Samagotchi::TurnNote.failed("credits ran out")])
    end
    expect(ask(hub.id, body.merge(request_id: "r2")).last).to include("status" => "timeout", "text" => "Sent to shop.")
  end

  it "says that the target still works while it does, with the same token" do
    answer = followed
    runs(shop, "s1")
    expect(wait(answer)).to include("status" => "timeout", "text" => "shop is still working.", "token" => answer["token"])
  end

  describe "a question in the target" do
    it "is asked in the target's name, also when it was asked before the token was made" do
      runs(shop, "s1", pending_question: question)
      answer = followed
      expect(answer).to include("status" => "timeout", "text" => "Sent to shop.")
      expect(wait(answer)).to include("status" => "waiting_for_answer", "text" => "shop asks: Gross or net prices? Choices: gross, net.",
                                      "question" => include("id" => "q1", "options" => %w[gross net]), "session_id" => shop.id)
    end

    it "keeps the words for a question only a full screen can answer" do
      runs(shop, "s1", pending_question: question.merge(kind: "approval"))
      expect(wait(followed)).to include("status" => "waiting_for_answer", "needs" => "detail", "text" => "chi needs an approval: open it on a full screen.")
    end

    it "of an older turn is not followed: the answer says where the message went and what it waits for" do
      runs(shop, "older", pending_question: question)
      expect(followed).to include("status" => "done", "session_id" => hub.id,
                                  "text" => "Sent to shop. shop waits for your answer to another question first.")
      hub_forwards(nil)
      expect(ask(hub.id, body.merge(request_id: "r2")).last["text"]).to eq("Sent to shop. shop waits for your answer to another question first.")
    end

    it "of an older turn that comes up while we wait is said in place of still working" do
      answer = followed
      runs(shop, "older")
      expect(wait(answer)["text"]).to eq("shop is still working.")
      update(shop, pending_question: question)
      expect(wait(answer)).to include("status" => "timeout", "text" => "shop waits for your answer to another question.")
    end

    it "of a later turn doesn't hide the answer: the message ran already, and the same key sent again reads it" do
      first = followed
      reply(shop, "s1", "90 euros.")
      runs(shop, "later", pending_question: question)
      again = ask(hub.id, body).last

      expect(again).to include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id)
      expect([wait(first), wait(again)].map { |answer| answer["text"] }).to eq(["From shop: 90 euros."] * 2)
      expect(deliveries.size).to eq(1)
    end

    it "doesn't hold the message when it is a step-limit one, or left by a worker that is gone" do
      update(shop, pending_question: question)
      expect(followed).to include("status" => "timeout", "session_id" => shop.id)
      own(shop)
      update(shop, pending_question: question.merge(kind: "continue"))
      expect(ask(hub.id, body.merge(request_id: "r2")).last).to include("status" => "timeout", "session_id" => shop.id)
    end
  end

  it "says how the target's turn ended when it left no answer" do
    { { outcome: "canceled" } => "From shop: the turn was canceled.",
      { outcome: "completed" } => "From shop: the turn ended with no visible answer.",
      { outcome: "completed", exhausted: true, limit: 5 } => "From shop: the turn ran out of iterations (5 steps) before it answered." }
      .each_with_index do |(fields, words), index|
      update(shop, last_turn: nil)
      hub_forwards
      answer = ask(hub.id, body.merge(request_id: "e#{index}")).last
      update(shop, last_turn: last_turn("s1", **fields))
      expect(wait(answer)).to include("status" => "no_reply", "text" => words)
    end

    answer = followed
    update(shop, last_turn: nil, status: "stopped")
    expect(wait(answer)).to include("status" => "stopped", "text" => "From shop: the session was stopped.")
    update(shop, status: "error", last_prompt: "no model")
    expect(wait(answer)).to include("status" => "error", "text" => "From shop: no model")
  end

  describe "where a finished wait becomes an answer" do
    it "follows a create that answers its first turn, with created" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      worker do |id, turn|
        hub_session = Samagotchi::Session.load(id, state_dir: state_dir)
        forwarded(hub_session, turn, shop, "s1")
        reply(hub_session, turn, hub_words)
      end
      answers = Array.new(2) { call("/api/sessions", body: { **body, dir: hub.working_directory }) }

      expect(answers.map(&:first)).to eq([201, 201])
      expect(answers.map { |_, answer| answer["created"] }).to eq([true, false])
      expect(answers.map(&:last)).to all(include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id, "token" => start_with("w1.")))
      # The same key twice: one turn in the hub, and last still names the hub.
      expect(deliveries.size).to eq(1)
      expect(Samagotchi::Web::LastAsk.recorded(state_dir: state_dir)).to eq(answers.first.last["forwarded_from"])
      expect(answers.last.last["forwarded_from"]).to eq(answers.first.last["forwarded_from"])
    end

    it "follows a retry of the same key through last, sending nothing twice" do
      hub_forwards
      Samagotchi::Web::LastAsk.record(hub.id, state_dir: state_dir)
      first = ask("last", body).last
      Samagotchi::LastForward.record(from: hub.id, to: shop.id, state_dir: state_dir)
      again = ask("last", body).last

      expect([first, again]).to all(include("session_id" => shop.id, "forwarded_from" => hub.id, "turn_id" => "s1"))
      expect(deliveries.size).to eq(1)
      expect(Samagotchi::Web::LastAsk.recorded(state_dir: state_dir)).to eq(hub.id)
    end

    it "follows the wait of a hub turn that took longer than one slice" do
      worker { |_id, turn| runs(hub, turn) }
      answer = ask(hub.id, body.merge(timeout: 0.05)).last
      expect(answer).to include("status" => "timeout", "text" => nil, "session_id" => hub.id)
      forwarded(hub, key, shop, "s1")
      reply(hub, key, hub_words)
      expect(wait(answer)).to include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id, "forwarded_from" => hub.id)
    end

    it "follows an answer's wait: the hub asked which project, then forwarded" do
      runs(hub, "t1", pending_question: question)
      update(hub, messages: [{ role: "user", content: "add 3", turn_id: "x", reply_for: Samagotchi::ReplyFor.parse("voice").to_file }])
      client = instance_double(Samagotchi::BridgeClient)
      allow(app).to receive(:bridge_client).with(hub.id).and_return(client)
      allow(client).to receive(:answer) do
        forwarded(hub, "t1", shop, "s1")
        reply(hub, "t1", hub_words)
        Samagotchi::BridgeClient::Response.new(status: 200, body: "{}")
      end

      answer = call("/api/sessions/#{hub.id}/answer", body: { id: "q1", selected: ["gross"], wait: 1 }).last
      expect(answer).to include("status" => "answered", "session_id" => hub.id)
      expect(answer["reply"]).to include("status" => "timeout", "text" => "Sent to shop.", "session_id" => shop.id, "forwarded_from" => hub.id)
      reply(shop, "s1", "Done.")
      expect(wait(answer["reply"])).to include("status" => "done", "text" => "From shop: Done.")
    end
  end

  describe "the answer as it was" do
    let(:as_before) { [{ "status" => "done", "text" => hub_words, "session_id" => hub.id }, [*today, "session_id", "request_id"]] }

    # The answer's values that tell, and its keys in their order.
    def answer_to(body)
      answer = ask(hub.id, body).last
      [answer.slice("status", "text", "session_id"), answer.keys]
    end

    it "without reply_for" do
      hub_forwards
      expect(answer_to(body.except(:reply_for))).to eq(as_before)
    end

    it "for a turn that forwarded nothing, two messages, or one that may not have arrived" do
      [[], [[shop, "s1"], [hub, "s2"]], [[shop, nil]]].each_with_index do |sent, index|
        worker do |_id, turn|
          sent.each { |to, to_turn| forwarded(hub, turn, to, to_turn) }
          reply(hub, turn, hub_words)
        end
        expect(answer_to(body.merge(request_id: "p#{index}"))).to eq(as_before)
      end
    end

    it "when the target can't be read: deleted meanwhile, or a broken file" do
      hub_forwards
      path = Samagotchi::Session.session_file(shop.id, state_dir: state_dir)
      File.write(path, "{")
      expect(answer_to(body)).to eq(as_before)
      File.delete(path)
      expect(answer_to(body.merge(request_id: "r2"))).to eq(as_before)
    end

    it "for a question of the hub's own turn" do
      worker do |_id, turn|
        forwarded(hub, turn, shop, "s1")
        runs(hub, turn, pending_question: question)
      end
      expect(ask(hub.id, body).last).to include("status" => "waiting_for_answer", "session_id" => hub.id, "text" => "Gross or net prices? Choices: gross, net.")
    end
  end

  it "goes one step only: a followed turn's own record is not followed" do
    answer = followed
    forwarded(shop, "s1", make("garden"), "g1")
    reply(shop, "s1", "Done.")
    expect(wait(answer)).to include("status" => "done", "text" => "From shop: Done.", "session_id" => shop.id)
  end

  it "waits for that very turn, not for a newer one of the target" do
    answer = followed
    reply(shop, "s2", "something else")
    expect(wait(answer)["status"]).to eq("timeout")
    reply(shop, "s1", "this one")
    expect(wait(answer)["text"]).to eq("From shop: this one")
  end

  it "lists the ask_follow feature in GET /api/info" do
    expect(call("/api/info", method: "GET").last["features"]).to include("ask_follow")
  end
end
