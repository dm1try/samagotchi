# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"
require "rack/mock"
require "socket"

require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/owner_lock"
require "samagotchi/bridge_client"
require "samagotchi/forwarded_turn"
require "samagotchi/interrupted_turn"
require "samagotchi/last_turn"

# A question spoken to the owner, and their next message to `last`
# (Web::AskRoutes#spoken, Web::LastAsk.hear). A worker is a double of
# SessionManager.deliver_turn and of its Bridge's answer; the client's socket
# is a real one, which a closed phone closes.
RSpec.describe Samagotchi::Web::App, "a question the owner heard" do
  around do |example|
    Dir.mktmpdir("web-heard") do |tmp|
      @tmp = File.realpath(tmp)
      @phone, @served = UNIXSocket.pair
      example.run
    ensure
      [@phone, @served, *@locks].each { |held| held.respond_to?(:release) ? held.release : held&.close }
    end
  end

  let(:state_dir) { File.join(@tmp, "state").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:app) do
    described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0, wait_poll_interval: 0.01)
  end
  let(:last_ask) { Samagotchi::Web::LastAsk }
  let(:hub) { make("hub") }
  let(:shop) { make("shop") }
  let(:question) { { id: "q1", question: "Gross or net prices?", options: %w[gross net] } }
  let(:deliveries) { [] }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  def call(path, body, phone: @served)
    env = Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1", method: "POST", input: JSON.generate(body))
    env[Samagotchi::Web::ClientSocket::ENV_KEY] = phone
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.to_a.join)]
  end

  def ask(id, prompt = "gross price of 3 lamps?", **more)
    call("/api/sessions/#{id}/ask", { prompt: prompt, reply_for: "voice", timeout: 0.1, **more }.compact)
  end

  def wait(answer, **) = call("/api/sessions/#{answer["session_id"]}/wait", { token: answer["token"], timeout: 0.1 }, **).last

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

  def update(session, **fields)
    Samagotchi::Session.load(session.id, state_dir: state_dir).tap do |s|
      fields.each { |field, value| s.public_send(:"#{field}=", value) }
    end.save(state_dir: state_dir)
  end

  # A worker runs +turn+ in the session now, which +client+ sent, and asks +asked+.
  def asks(session, turn, asked = question, client: "web:unnamed")
    (@locks ||= []) << Samagotchi::OwnerLock.acquire(dir_of(session), kind: "worker") unless (@owned ||= []).include?(session.id)
    @owned << session.id
    update(session, status: "running", pending_question: asked,
                    messages: [{ role: "user", content: "price?", turn_id: turn, client_id: client }],
                    interrupted_turn: Samagotchi::InterruptedTurn.new(id: "x", started_at: Time.now.iso8601, at: Time.now.iso8601, iteration: 1, enqueued_id: turn))
  end

  # Each message delivered runs as its turn: the block does what the turn did.
  def worker
    allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |id, prompt:, **options|
      turn = options[:enqueued_id] || "t#{deliveries.size + 1}"
      deliveries << [id, prompt]
      yield id, turn
      Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge, ack: { "enqueued_id" => turn })
    end
  end

  def heard = last_ask.heard(state_dir: state_dir)&.then { |h| [h.session, h.question] }

  describe "what counts as heard" do
    it "is the question of the ask's own turn, and no longer once an answer without one went out" do
      worker { |_id, turn| asks(hub, turn) }
      expect(ask(hub.id).last).to include("status" => "waiting_for_answer")
      expect(heard).to eq([hub.id, "q1"])

      worker { |_id, turn| reply(shop, turn, "90 euros.") }
      ask(shop.id)
      expect(heard).to be_nil
    end

    it "is the question of the session the message was forwarded to, heard at the end of the wait" do
      worker do |_id, turn|
        Samagotchi::ForwardedTurn.record(dir_of(hub), turn, to: shop.id, to_turn: "s1")
        reply(hub, turn, "Sent to shop.")
      end
      answer = ask(hub.id).last
      expect(wait(answer)["status"]).to eq("timeout")
      expect(heard).to be_nil
      asks(shop, "s1", client: "forward:#{hub.id}")
      expect(wait(answer)["text"]).to start_with("shop asks:")
      expect(heard).to eq([shop.id, "q1"])
      expect(last_ask.recorded(state_dir: state_dir)).to eq(hub.id)
    end

    it "is the question of a create's first turn, and of an answer's wait" do
      worker { |id, turn| asks(Samagotchi::Session.load(id, state_dir: state_dir), turn) }
      _, answer = call("/api/sessions", { prompt: "plan my day", reply_for: "voice", timeout: 0.1, dir: hub.working_directory })
      expect(heard).to eq([answer["session_id"], "q1"])

      asks(hub, "t1")
      update(hub, messages: [{ role: "user", content: "add 3", turn_id: "t1", reply_for: Samagotchi::ReplyFor.parse("voice").to_file }])
      client = instance_double(Samagotchi::BridgeClient)
      allow(app).to receive(:bridge_client).with(hub.id).and_return(client)
      allow(client).to receive(:answer) do
        update(hub, pending_question: question.merge(id: "q2"))
        Samagotchi::BridgeClient::Response.new(status: 200, body: "{}")
      end
      call("/api/sessions/#{hub.id}/answer", { id: "q1", selected: ["net"], wait: 1, client_id: "cli:answer" })
      expect(heard).to eq([answer["session_id"], "q1"])
      update(hub, pending_question: question)
      call("/api/sessions/#{hub.id}/answer", { id: "q1", selected: ["net"], wait: 1 })
      expect(heard).to eq([hub.id, "q2"])
    end

    it "is not a question the phone was gone for, nor one asked without reply_for" do
      worker { |_id, turn| asks(hub, turn) }
      ask(hub.id, reply_for: nil)
      expect(heard).to be_nil
      @phone.close
      update(hub, status: "idle", pending_question: nil)
      expect(ask(hub.id).last["status"]).to eq("waiting_for_answer")
      expect(heard).to be_nil
    end

    it "is not an approval, a spending question or one only the owner may pick" do
      [{ kind: "approval" }, { kind: "hook" }, { user_only: true }].each do |more|
        update(hub, status: "idle", pending_question: nil)
        worker { |_id, turn| asks(hub, turn, question.merge(more)) }
        expect(ask(hub.id).last).to include("status" => "waiting_for_answer", "needs" => "detail")
        expect(heard).to be_nil
      end
    end

    it "is not what an agent was asked, by its ask or through a token" do
      last_ask.hear(shop.id, "q0", state_dir: state_dir)
      worker { |_id, turn| asks(hub, turn, client: "agent:claude") }
      ask(hub.id, client_id: "agent:claude", request_id: "a1")
      expect(heard).to eq([shop.id, "q0"])

      turn = Samagotchi::SessionInbox.enqueued_id_for("ask:a1")
      target = Samagotchi::ReplyWait::Target.new(turn: turn, queued: true)
      token = Samagotchi::SessionAccess::Exchange::Token.dump(hub.id, target, reply_for: Samagotchi::ReplyFor.parse("voice"))
      expect(wait({ "session_id" => hub.id, "token" => token })["status"]).to eq("waiting_for_answer")
      expect(heard).not_to eq([hub.id, "q1"])
    end
  end

  describe "the next ask of last" do
    let(:answered) { [] }
    let(:bridge) { { status: 200 } }

    # shop's worker takes the answer to the question it has now; the block
    # does what its turn does next.
    def shop_answers(session = shop, &after)
      allow_any_instance_of(Samagotchi::SessionAccess::Local).to receive(:answer) do |_access, id, question_id:, selected:, freeform:, client_id:, **|
        next response(bridge[:status]) unless bridge[:status] == 200

        pending = Samagotchi::Session.load(id, state_dir: state_dir).pending_question
        next response(409, "error" => "question_not_pending") unless id == session.id && pending&.id == question_id

        answered << [question_id, selected, freeform, client_id]
        update(session, pending_question: nil)
        after&.call
        response(200)
      end
    end

    def response(status, body = {}) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

    # shop asked, and the phone said so.
    def heard_from_shop(at: Time.now)
      asks(shop, "s1")
      last_ask.record(hub.id, state_dir: state_dir)
      last_ask.hear(shop.id, "q1", state_dir: state_dir, at: at)
      worker { |_id, turn| reply(shop, turn, "ok") }
    end

    it "answers the question heard, with the option the words name, and says what came of it" do
      heard_from_shop
      shop_answers { reply(shop, "s1", "Three lamps are **90** euros.") }
      status, body = ask("last", "Net.", request_id: "r1")

      expect([status, body]).to match([200, include("status" => "done", "text" => "Three lamps are 90 euros.", "session_id" => shop.id, "request_id" => "r1")])
      expect(answered).to eq([["q1", ["net"], nil, nil]])
      expect(deliveries).to be_empty
      # The conversation is there now, and the next message is a message.
      expect(last_ask.recorded(state_dir: state_dir)).to eq(shop.id)
      update(shop, status: "idle")
      ask("last", "and 4 lamps?", request_id: "r2")
      expect(deliveries).to eq([[shop.id, "and 4 lamps?"]])
      expect(answered.size).to eq(1)
    end

    it "answers with the words themselves when they name no option" do
      heard_from_shop
      shop_answers { reply(shop, "s1", "ok") }
      ask("last", "net, but gross for the blue one")
      expect(answered).to eq([["q1", [], "net, but gross for the blue one", nil]])
    end

    it "gives a token while the turn goes on, and the turn's next question is heard in its turn" do
      heard_from_shop
      shop_answers
      _, body = ask("last", "net", request_id: "r1")
      expect(body).to include("status" => "timeout", "session_id" => shop.id, "token" => start_with("w1."))
      asks(shop, "s1", question.merge(id: "q2", question: "Which colour?", options: %w[red blue]))
      expect(wait(body)).to include("status" => "waiting_for_answer", "text" => "Which colour? Choices: red, blue.")
      expect(heard).to eq([shop.id, "q2"])
    end

    it "wins over a message forwarded since" do
      heard_from_shop
      last_ask.record(hub.id, state_dir: state_dir, asked_at: Time.now - 5, retried: true)
      Samagotchi::LastForward.record(from: hub.id, to: make("garden").id, state_dir: state_dir)
      shop_answers
      ask("last", "net")
      expect(answered.map(&:first)).to eq(%w[q1])
    end

    describe "a question that wasn't heard" do
      before do
        asks(shop, "s1")
        last_ask.record(shop.id, state_dir: state_dir)
        worker { raise "nothing is sent" }
        shop_answers { reply(shop, "s1", "90 euros.") }
      end

      let(:read_first) { "Your message was not sent. shop asks: Gross or net prices? Choices: gross, net." }

      it "is said first, nothing sent or answered; then the next message answers it" do
        expect(ask("last", "add milk")).to match([409, include("error" => "waiting", "detail" => read_first, "question" => include("id" => "q1"))])
        expect(answered).to be_empty
        expect(ask("last", "two").last["text"]).to eq("90 euros.")
        expect(answered).to eq([["q1", ["net"], nil, nil]])
      end

      it "is one heard more than half an hour ago" do
        last_ask.hear(shop.id, "q1", state_dir: state_dir, at: Time.now - (30 * 60) - 5)
        expect(ask("last", "add milk")).to match([409, include("detail" => read_first)])
        expect(answered).to be_empty
      end

      it "stays so when the phone was gone as it was said, and for a retry of the message it stopped" do
        phone_gone = UNIXSocket.pair.tap { |ours, _| ours.close }.last
        body = { prompt: "add milk", reply_for: "voice", request_id: "r1", timeout: 0.1 }
        2.times { expect(call("/api/sessions/last/ask", body, phone: phone_gone).last["detail"]).to eq(read_first) }
        expect(heard).to be_nil
        2.times { expect(call("/api/sessions/last/ask", body).last["detail"]).to eq(read_first) }
        expect(heard).to eq([shop.id, "q1"])
        expect(answered).to be_empty
      ensure
        phone_gone.close
      end

      it "keeps today's words without reply_for, by the session's own id, and for an agent" do
        today = include("error" => "waiting", "detail" => "a question waits for an answer")
        expect(ask("last", "net", reply_for: nil)).to match([409, today])
        expect(ask(shop.id, "net")).to match([409, today])
        expect(ask("last", "net", client_id: "agent:claude")).to match([409, today])
        expect([heard, answered]).to eq([nil, []])
      end

      it "is an approval's or a spending question's for ever: a yes answers nothing, however often" do
        { "approval" => "chi needs an approval: open it on a full screen.",
          "hook" => "chi has a question only a full screen can answer: open it there." }.each do |kind, words|
          update(shop, pending_question: question.merge(kind: kind, options: %w[yes no]))
          2.times { expect(ask("last", "yes")).to match([409, include("detail" => "Your message was not sent. #{words}", "needs" => "detail")]) }
          last_ask.hear(shop.id, "q1", state_dir: state_dir)
          expect(ask("last", "yes").first).to eq(409)
        end
        expect(answered).to be_empty
      end
    end

    it "sends nothing when the question was answered elsewhere, also when another one waits by then; the next message goes out" do
      gone = [409, include("error" => "question_not_pending", "detail" => "That question is no longer open. Your message was not sent.")]
      [nil, question.merge(id: "q2"), question.merge(id: "q3", kind: "approval")].each_with_index do |now, index|
        heard_from_shop
        shop_answers
        update(shop, pending_question: now)
        2.times { expect(ask("last", "net", request_id: "g#{index}")).to match(gone) }
        expect(heard).to be_nil
      end
      expect([answered, deliveries]).to eq([[], []])
      update(shop, status: "idle", pending_question: nil)
      last_ask.record(shop.id, state_dir: state_dir)
      expect(ask("last", "net", request_id: "g9").first).to eq(200)
      expect(deliveries).to eq([[shop.id, "net"]])
    end

    it "sends nothing when the browser was faster, or the session or its worker is gone" do
      heard_from_shop
      bridge[:status] = 409
      shop_answers
      expect(ask("last", "net").last["detail"]).to start_with("That question is no longer open.")

      last_ask.hear(shop.id, "q1", state_dir: state_dir)
      File.delete(Samagotchi::Session.session_file(shop.id, state_dir: state_dir))
      expect(ask("last", "net").last["detail"]).to start_with("That question is no longer open.")
      last_ask.hear(make("garden", status: "running", pending_question: question).id, "q1", state_dir: state_dir)
      expect(ask("last", "net").last["detail"]).to start_with("That question is no longer open.")
      expect([answered, deliveries]).to eq([[], []])
    end

    it "leaves a step-limit question its options only: other words are a message, as ever" do
      limit = question.merge(kind: "continue", question: "Continue it?", options: %w[Continue Stop])
      heard_from_shop
      update(shop, status: "idle", pending_question: limit)
      last_ask.record(shop.id, state_dir: state_dir)
      last_ask.hear(shop.id, "q1", state_dir: state_dir)
      shop_answers { reply(shop, "s1", "done") }
      ask("last", "add milk")
      expect([answered, deliveries]).to eq([[], [[shop.id, "add milk"]]])
      last_ask.hear(shop.id, "q1", state_dir: state_dir)
      ask("last", "continue")
      expect(answered).to eq([["q1", ["Continue"], nil, nil]])
    end

    it "answers nothing for an agent, nor as a session command" do
      heard_from_shop
      last_ask.record(shop.id, state_dir: state_dir, retried: true)
      shop_answers
      expect(ask("last", "net", client_id: "agent:claude")).to match([409, include("error" => "waiting", "detail" => "a question waits for an answer")])
      expect(heard).to eq([shop.id, "q1"])
      ask("last", "/model x")
      expect(answered).to be_empty
    end

    describe "the same request_id again, after a lost reply" do
      it "waits for what the answer led to: answered once, no message" do
        heard_from_shop
        shop_answers
        expect(ask("last", "net", request_id: "r1").last["status"]).to eq("timeout")
        reply(shop, "s1", "90 euros.")
        update(shop, status: "idle")
        2.times { expect(ask("last", "net", request_id: "r1").last).to include("status" => "done", "text" => "90 euros.", "session_id" => shop.id) }
        expect([answered.size, deliveries]).to eq([1, []])
      end

      it "never answers the turn's next question: it says that one again" do
        heard_from_shop
        shop_answers { update(shop, pending_question: question.merge(id: "q2", question: "Which colour?", options: %w[net blue])) }
        answers = Array.new(2) { ask("last", "net", request_id: "r1").last }
        expect(answers).to all(include("status" => "waiting_for_answer", "text" => "Which colour? Choices: net, blue."))
        expect(answered.map(&:first)).to eq(%w[q1])
        expect(heard).to eq([shop.id, "q2"])
      end

      it "gives the same answer again when the worker didn't take it" do
        heard_from_shop
        shop_answers { reply(shop, "s1", "90 euros.") }
        bridge[:status] = 408
        expect(ask("last", "net", request_id: "r1")).to match([504, include("error" => "worker_timeout", "detail" => include("still open"))])
        bridge[:status] = 200
        expect(ask("last", "net", request_id: "r1").last["text"]).to eq("90 euros.")
        expect([answered.size, deliveries]).to eq([1, []])
      end

      it "says what came of the question when the first try may have gone in after all" do
        heard_from_shop
        shop_answers { reply(shop, "s1", "90 euros.") && raise(Errno::ETIMEDOUT) }
        expect(ask("last", "net", request_id: "r1")).to match([504, include("error" => "worker_timeout")])
        expect(ask("last", "net", request_id: "r1").last).to include("status" => "done", "text" => "90 euros.")
        expect([answered.size, deliveries]).to eq([1, []])
      end

      it "of an ask whose reply was a question answers nothing, also after another session was asked" do
        last_ask.record(hub.id, state_dir: state_dir)
        worker { |_id, turn| asks(hub, turn) }
        shop_answers(hub)
        2.times { expect(ask("last", "price?", request_id: "r1").last).to include("status" => "waiting_for_answer", "session_id" => hub.id) }
        expect(deliveries.size).to eq(1)

        # Another phone asked shop meanwhile, and heard its question.
        last_ask.record(shop.id, state_dir: state_dir)
        asks(shop, "s1", question.merge(id: "q5"))
        last_ask.hear(shop.id, "q5", state_dir: state_dir)
        expect(ask("last", "price?", request_id: "r1").last).to include("status" => "waiting_for_answer", "session_id" => hub.id)
        expect([deliveries.size, answered]).to eq([1, []])
      end

      it "of an ask from before the keys were kept answers nothing either (the session ran it)" do
        turn = Samagotchi::SessionInbox.enqueued_id_for("ask:r1")
        asks(hub, turn)
        last_ask.record(hub.id, state_dir: state_dir)
        last_ask.hear(hub.id, "q1", state_dir: state_dir)
        shop_answers(hub)
        expect(ask("last", "price?", request_id: "r1").last["status"]).to eq("waiting_for_answer")
        expect(answered).to be_empty
      end

      it "at the same moment answers once, and both say the same" do
        heard_from_shop
        shop_answers { reply(shop, "s1", "90 euros.") }
        both = Array.new(2) { Thread.new { ask("last", "net", request_id: "r1").last["text"] } }.map { |asking| join!(asking, "an ask").value }
        expect(both).to eq(["90 euros."] * 2)
        expect(answered.size).to eq(1)
      end
    end

    it "of two phones at the same moment takes one answer and tells the other" do
      heard_from_shop
      shop_answers { reply(shop, "s1", "90 euros.") }
      # The second one reads the question as open, the first one's answer is in by its post.
      session = Samagotchi::Session.load(shop.id, state_dir: state_dir)
      ask("last", "net", request_id: "r1")
      last_ask.hear(shop.id, "q1", state_dir: state_dir)
      allow(app).to receive(:open_question).and_return(session.pending_question)
      expect(ask("last", "gross", request_id: "r2")).to match([409, include("detail" => "That question is no longer open. Your message was not sent.")])
      expect(answered.map { |answer| answer[1] }).to eq([["net"]])
    end
  end

  it "lists the ask_last_answers feature in GET /api/info" do
    env = Rack::MockRequest.env_for("/api/info", "HTTP_HOST" => "127.0.0.1")
    expect(JSON.parse(app.call(env).last.to_a.join)["features"]).to include("ask_last_answers")
  end
end
