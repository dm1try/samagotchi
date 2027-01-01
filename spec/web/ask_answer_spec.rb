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
end
