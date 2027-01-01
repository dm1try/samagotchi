# frozen_string_literal: true

require "timeout"
require "tmpdir"
require "spec_helper"
require "support/test_backend"
require "support/bridge_parts"
require "support/worker_fixtures"
require "samagotchi/bridge"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/child_reports"
require "samagotchi/tools/delegate_wait"
require "samagotchi/unanswered_limit"

# A child's card on a parent nobody is there for, between real Bridges: the
# card closes after the limit of the parent's turn, and what the parent's
# model is told about the call comes from the child, whose question it is.
RSpec.describe Samagotchi::Tools::DelegateWait, "a child's card nobody answers" do
  include BridgeParts
  include WorkerFixtures

  let(:state_dir) { Dir.mktmpdir("relay-limit") }
  let(:top) { new_session }
  let(:child) { new_session(parent_id: top.id) }
  let!(:parent_engine) { worker(top) }
  let!(:child_engine) { worker(child) }
  let(:parent_events) { [].tap { |seen| parent_engine.subscribe(observer: ->(event) { seen << event }) } }
  let(:peers) { Samagotchi::Engine::PeerView.new(parent_engine) }
  let(:label) { "approval relayed to your user: execute: git push" }
  let(:leave_it) do
    ". Do not run it yourself or delegate it again in this turn: go on with the work that does not need it, " \
      "and end your reply with what waits for the user"
  end
  let(:still_open) { "#{label} → nobody answered here; it still waits for the user on the child#{leave_it}" }
  let(:not_run) { "#{label} → nobody answered in time; the call was not run#{leave_it}" }

  before do
    WebMock.allow_net_connect!
    stub_const("Samagotchi::QuestionDesk::WATCH_INTERVAL", 0.05)
    stub_const("Samagotchi::Tools::DelegateWait::POLL_INTERVAL", 0.05)
    stub_const("Samagotchi::Tools::DelegateRelay::OTHERS_EVERY", 0.05)
    # 0.3 s.
    stub_const("Samagotchi::UnansweredLimit::UNATTENDED_MINUTES", 0.005)
    allow(parent_engine).to receive(:peer_state_dir).and_return(state_dir)
    parent_events
  end

  after do
    @threads&.each { |thread| thread.kill.join }
    @bridges&.each(&:stop)
    WebMock.disable_net_connect!
    FileUtils.rm_rf(state_dir)
  end

  def new_session(parent_id: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd, parent_id: parent_id).tap do |s|
      s.last_prompt = "push it"
      s.status = "running" if parent_id
      s.save(state_dir: state_dir)
    end
  end

  def worker(session)
    engine = Samagotchi::Engine.new(client: test_client)
    engine.interface = :worker
    engine.session_state_dir = state_dir
    engine.session = Samagotchi::Session.load(session.id, state_dir: state_dir)
    (@bridges ||= []) << Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: session.id,
                                                heartbeat_interval: 0.2).start
    hold_worker(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
    engine
  end

  # The parent's turn, as its tools see it.
  def turn(unattended:)
    context = Samagotchi::TurnContext.none(id: SecureRandom.uuid, session: parent_engine.session, unattended: unattended)
    parent_engine.turn_state.begin!(context: context, controller: Samagotchi::CancellationController.new, sink: nil)
  end

  def approval(closes_after: nil, command: "git push")
    { question: "execute: #{command}", options: ["Allow once", "Deny"], header: "Approve tool call?", multi_select: false,
      allow_freeform: true, kind: "approval", approval: { tool: "execute", command: command, scopes: %w[once] },
      closes_after: closes_after }.compact
  end

  def ask(engine, fields)
    box = {}
    (@threads ||= []) << Thread.new { box[:answer] = engine.open_question(fields) }
    wait_for("the child's question") { engine.pending_question && saved_question(engine.session) }
    box
  end

  def saved_question(session) = Samagotchi::Session.load(session.id, state_dir: state_dir).pending_question

  # timeout-ok: a hang guard: the wait's own timeout returns it
  def wait(timeout: 1, on: child) = Timeout.timeout(20) { described_class.call(on.id, peers: peers, timeout: timeout) }

  def cards = parent_events.select { |event| event[:type] == :question_requested }.map { |event| event[:pending_question] }
  def closes = parent_events.select { |event| event[:type] == :question_cancelled }.map { |event| event[:reason] }

  # Runs as the card has closed and before the child is asked about it.
  def once_the_card_closed
    allow(Samagotchi::Tools::DelegateRelay).to receive(:closed).and_wrap_original do |original, *args, **fields|
      yield
      original.call(*args, **fields)
    end
  end

  def finish_child(text)
    session = Samagotchi::Session.load(child.id, state_dir: state_dir)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: state_dir), text)
    session.status = "idle"
    session.save(state_dir: state_dir)
  end

  context "in a turn nobody is there for" do
    before { turn(unattended: true) }

    it "ends the wait with the card when the child waits for the user; its reply after a late answer there is a report, once" do
      answer = ask(child_engine, approval)
      id = child_engine.pending_question.id
      cursor = Samagotchi::Tools::DelegateCursors.get(top.id, child.id, state_dir: state_dir)
      waiting = "session: #{child.id}\nstatus: question\n#{still_open}\n" \
                "The child can't go on until the user answers its question there. chi brings its reply here by itself as a " \
                "delegate report when it ends its turn (also after you end yours); don't wait for it with delegate_result."

      expect(wait(timeout: 600)).to eq(waiting)
      expect([cards.size, cards.first[:closes_after], closes]).to eq([1, 0.005, ["unanswered"]])
      expect(child_engine.pending_question).to have_attributes(id: id, status: "pending", relayed_to: nil)
      # Asked for again in that turn: no second card, the same at once.
      expect(wait(timeout: 600)).to eq(waiting)
      expect(cards.size).to eq(1)
      expect(Samagotchi::Tools::DelegateCursors.get(top.id, child.id, state_dir: state_dir)).to eq(cursor)

      child_engine.answer_question(id: id, selected: ["Allow once"])
      wait_for("the late answer") { answer[:answer] }
      expect(answer[:answer].to_h).to include(selected: ["Allow once"])
      finish_child("pushed")
      reports = Samagotchi::ChildReports.new(session_id: top.id, state_dir: state_dir)
      texts = Array.new(2) do
        Samagotchi::SessionInbox.write_ring(Samagotchi::Session.session_dir(top.id, state_dir: state_dir), child_id: child.id, why: "done")
        reports.take.map(&:text).tap { reports.commit }
      end
      expect(texts).to eq([["session: #{child.id}\nstatus: answered\n---\npushed"], []])
    end

    it "says how the reply comes when no report does (delegate.reports off), or none that wakes" do
      ask(child_engine, approval)
      allow(Samagotchi::ChildRing).to receive(:mode).and_return("off")
      expect(wait(timeout: 600)).to end_with("its question there. delegate_result #{child.id} waits for its reply after that.")
      allow(Samagotchi::ChildRing).to receive(:mode).and_return("queue")
      expect(wait(timeout: 600)).to include("its question there. chi adds its reply to your turn at its next step")
    end

    it "says the call was not run when the child's own limit closed it, and gives the child's reply" do
      answer = ask(child_engine, approval(closes_after: 0.005))
      (@threads << Thread.new do
        wait_for("the child's limit") { answer[:answer] }
        finish_child("did the rest")
      end)

      expect(wait(timeout: 10)).to eq("session: #{child.id}\nstatus: answered\n#{not_run}\n---\ndid the rest")
      expect(closes).to eq(["unanswered"])
      expect(answer[:answer]).to include(reason: "unanswered")
    end

    # B's card isn't opened once A's closed unanswered; B's own limit runs on.
    it "says of a question with its own limit, not shown after another one closed here, that it closes by itself there" do
      other = new_session(parent_id: top.id)
      other_engine = worker(other)
      ask(child_engine, approval(closes_after: 0.005))
      expect(wait).to include("#{not_run}\n")
      late = ask(other_engine, approval(closes_after: 0.02, command: "rm -rf tmp"))

      expect(wait(on: other)).to include("approval relayed to your user: execute: rm -rf tmp → not shown here, as nobody answers in " \
                                         "this turn; the child closes it by itself if nobody answers there#{leave_it}\n")
      expect(cards.size).to eq(1)
      wait_for("the other child's own limit") { late[:answer] }
      expect(late[:answer]).to include(reason: "unanswered")
    end

    it "says the same of one shown here whose own limit is the longer" do
      ask(child_engine, approval(closes_after: 5))
      expect(wait).to include("#{label} → nobody answered here; the child closes it by itself if nobody answers there#{leave_it}\n")
      expect(cards.first[:relay]).to include(outlives_card: true)
    end

    it "never says that of a call the user answered on the child as the card closed" do
      answer = ask(child_engine, approval)
      id = child_engine.pending_question.id
      once_the_card_closed do
        child_engine.answer_question(id: id, selected: ["Allow once"])
        wait_for("the answer") { answer[:answer] }
      end
      expect(wait).to include("#{label} → closed on the child\n")
      expect(closes).to eq(["unanswered"])
    end

    it "says it still waits also when the child never heard that the card opened" do
      ask(child_engine, approval)
      allow(Samagotchi::Tools::DelegateRelay).to receive(:post).and_wrap_original do |original, client, action, *args, **extra|
        original.call(client, action, *args, **extra) unless action == "opened"
      end
      expect(wait).to include("#{still_open}\n")
    end

    it "says the worker is gone when the child can't be asked" do
      ask(child_engine, approval)
      once_the_card_closed { @bridges.last.stop }
      expect(wait).to include("#{label} → not delivered (the child's worker is gone)\n")
    end

    it "gives a hook's question no limit" do
      allow(Samagotchi::Tools::DelegateRelay).to receive(:relay?).and_return(true)
      ask(child_engine, { question: "Spent $5.", header: "Cost cap", options: %w[Continue Stop], effects: %w[spend deny],
                          multi_select: false, allow_freeform: false, kind: "hook", hook: "cost-cap" })
      @threads << Thread.new { wait }
      card = wait_for("the cap's card") { parent_engine.pending_question }
      expect(card.closes_after).to be_nil
      sleep(0.5) # sleep-ok: past the turn's limit, which must not close it
      expect(parent_engine.pending_question&.id).to eq(card.id)
    end

    it "shows no card of a child it doesn't wait for: that question stays open there" do
      other = new_session(parent_id: top.id)
      other_engine = worker(other)
      ask(other_engine, approval(command: "rm -rf tmp"))
      finish_child("done")

      expect(wait(timeout: 5)).to eq("session: #{child.id}\nstatus: answered\n---\ndone")
      update_running(child)
      expect(wait).to include("no reply yet after 1 s")
      expect(cards).to eq([])
      expect(other_engine.pending_question).to have_attributes(status: "pending", relayed_to: nil)
    end
  end

  context "in a person's turn" do
    before { turn(unattended: false) }

    it "says the call was not run when the answer here came just after the child's question closed unanswered" do
      late = ask(child_engine, approval(closes_after: 0.005))
      # The card's watch hasn't seen the child's question go.
      allow(Samagotchi::Tools::DelegateRelay).to receive(:watch).and_return(-> {})
      box = {}
      allow(Samagotchi::Tools::DelegateRelay).to receive(:settle).and_wrap_original do |original, _cancelled, *args, **fields|
        wait_for("the child's limit") { late[:answer] }
        answer = Samagotchi::QuestionAnswer.new(id: "x", selected: ["Allow once"], selected_indices: [0], freeform: nil)
        box[:result] = original.call(answer, *args, **fields)
      end
      expect(wait).to include("#{not_run}\n")
      expect(box[:result].stopped).to be(false)
    end

    it "gives the card no limit, and shows the other children's too" do
      other = new_session(parent_id: top.id)
      ask(worker(other), approval(command: "rm -rf tmp"))
      @threads << Thread.new { wait(timeout: 5) }
      card = wait_for("the other child's card") { parent_engine.pending_question }
      expect(card.relay[:child_id]).to eq(other.id)
      expect(card.closes_after).to be_nil
      sleep(0.5) # sleep-ok: past the limit an unattended turn has
      expect(parent_engine.pending_question&.id).to eq(card.id)
    end

    it "says on the card that the child's limit closes it, and still shows the next one" do
      ask(child_engine, approval(closes_after: 0.005))
      expect(wait).to include("#{not_run}\n")
      expect(cards.map { |card| card[:closes_after] }).to eq([0.005])

      ask(child_engine, approval(closes_after: 5, command: "git push --tags"))
      @threads << Thread.new { wait }
      expect(wait_for("the next card") { parent_engine.pending_question }.closes_after).to eq(5)
    end
  end

  def update_running(session)
    saved = Samagotchi::Session.load(session.id, state_dir: state_dir)
    saved.status = "running"
    saved.save(state_dir: state_dir)
  end
end
