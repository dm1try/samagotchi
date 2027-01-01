# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/question_desk"
require "samagotchi/session"
require "samagotchi/cancellation_controller"
require "samagotchi/guardrails/approval"

# A question that carries closes_after closes by itself when nobody answers,
# and the later ones of its turn aren't opened. Times come from a clock the
# examples move: 5 s at most count for each look at it.
RSpec.describe Samagotchi::QuestionDesk, "a question nobody answers" do
  let(:tmpdir) { Dir.mktmpdir("question-limit") }
  let(:seen) { [] }
  let(:on_event) { [] }
  # The seconds each read of the clock adds: 0 stands still.
  let(:pace) { { step: 0.0, now: 100.0 } }
  let(:turn) { { id: "turn-1", person_waiting: false } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w").tap { |s| s.save(state_dir: tmpdir) }
  end
  let(:desk) do
    described_class.new(session: -> { session }, state_dir: -> { tmpdir },
                        emit: lambda { |e|
                          on_event.each { |hook| hook.call(e) }
                          seen << e
                        },
                        cancel_controller: -> { Thread.current[:controller] }, interface: -> { :worker }, user_input: ->(_) {},
                        turn_id: -> { turn[:id] }, person_waiting: -> { turn[:person_waiting] },
                        clock: -> { pace[:step].zero? ? pace[:now] : pace[:now] += pace[:step] })
  end
  let(:approval) do
    { question: "execute: git push", options: ["Allow once", "Deny"], multi_select: false, allow_freeform: true, kind: "approval",
      approval: { tool: "execute", scopes: ["once"] }, closes_after: 1 }
  end
  let(:second_approval) { approval.merge(question: "execute: rm") }
  let(:cap) { { question: "Raise the cap?", options: %w[Raise Stop], multi_select: false, allow_freeform: false, kind: "hook", hook: "cost-cap" } }
  let(:not_shown) { { error: "cancelled", reason: "unanswered" } }

  before do
    stub_const("Samagotchi::QuestionDesk::WATCH_INTERVAL", 0.02)
    stub_const("Samagotchi::QuestionDesk::LOOK_INTERVAL", 0.005)
    desk
  end

  after do
    @askers&.each { |t| t.kill.join }
    FileUtils.rm_rf(tmpdir)
  end

  QuestionLimitAsker = Struct.new(:thread, :box) do
    def result = box[:result]
  end

  def ask(fields, controller: nil, **opts)
    box = {}
    thread = Thread.new do
      Thread.current[:controller] = controller
      box[:result] = desk.open_question(fields, **opts)
    end
    thread.report_on_exception = false
    (@askers ||= []) << thread
    QuestionLimitAsker.new(thread, box)
  end

  def ask_open(fields, **)
    asker = ask(fields, **)
    wait_for("#{fields[:question]} open") { desk.pending&.question == fields[:question] && requested.last == fields[:question] }
    asker
  end

  def ask_behind(fields, **)
    asker = ask(fields, **)
    wait_for("#{fields[:question]} in line") { desk.waiting.positive? }
    asker
  end

  def finish(asker)
    join!(asker.thread, "the question")
    asker.result
  end

  def requested = seen.select { |e| e[:type] == :question_requested }.map { |e| e[:pending_question][:question] }
  def answer_open(label) = desk.answer(id: desk.pending.id, selected: [label])
  def saved = Samagotchi::Session.load(session.id, state_dir: tmpdir).pending_question
  def time_runs = pace[:step] = 5.0
  def time_stands = pace[:step] = 0.0

  # An approval that closed because nobody answered it.
  def leave_unanswered(fields = approval)
    time_runs
    finish(ask(fields)).tap { time_stands }
  end

  it "tells closed: each question's end with the turn it was asked in, also of one that closed unanswered or was never shown" do
    closed = []
    desk.instance_variable_set(:@closed, ->(fields, result, turn_id) { closed << [fields[:question], result, turn_id] })
    unanswered = leave_unanswered
    never_shown = finish(ask(second_approval))
    asker = ask_open(cap)
    turn[:id] = "turn-2"
    answer_open("Stop")
    answer = finish(asker)
    expect(closed).to eq([[approval[:question], unanswered, "turn-1"], [second_approval[:question], never_shown, "turn-1"],
                          [cap[:question], answer, "turn-1"]])
  end

  describe "the open card" do
    it "closes as unanswered, is out of the file, and says how long it waited" do
      time_runs
      result = finish(ask(approval))
      id = seen.first[:pending_question][:id]
      expect(result).to eq(error: "cancelled", reason: "unanswered", id: id)
      expect(seen.last).to include(type: :question_cancelled, id: id, reason: "unanswered", kind: "approval", waited_s: 60)
      expect(desk.pending).to be_nil
      expect(saved).to be_nil
      expect { desk.answer(id: id, selected: ["Allow once"]) }.to raise_error(described_class::NotPending)
    end

    it "waits on without a limit (a hook's question, a cap)" do
      looks = 0
      time_runs
      asker = ask_open(cap, watch: lambda {
        looks += 1
        nil
      })
      wait_for("a minute of looks") { looks > 20 }
      expect(asker.thread).to be_alive
      answer_open("Stop")
      expect(finish(asker).to_h).to include(selected: ["Stop"])
    end

    it "leaves the standing step-limit question alone" do
      desk.post(cap.merge(kind: "continue", question: "Continue it?"), on_answer: ->(_answer, client_id:) {})
      leave_unanswered
      expect(desk.pending.kind).to eq("continue")
      expect(requested).to eq(["Continue it?", approval[:question], "Continue it?"])
    end

    it "gives an answer that came before the limit was looked at" do
      # Answered as the card goes out; its first look finds the time long over.
      on_event << lambda { |e|
        next unless e[:type] == :question_requested

        desk.answer(id: e[:pending_question][:id], selected: ["Deny"])
        pace[:step] = 5.0
      }
      expect(finish(ask(approval.merge(closes_after: 0.001))).to_h).to include(selected: ["Deny"])
    end

    it "ends as stopped when its turn was stopped, also when the limit is over" do
      controller = Samagotchi::CancellationController.new
      on_event << lambda { |e|
        next unless e[:type] == :question_requested

        controller.cancel!(:user)
        pace[:step] = 5.0
      }
      expect(finish(ask(approval.merge(closes_after: 0.001), controller: controller))).to include(reason: "user")
    end

    it "ends as stopped when its watch gives a reason after the Stop" do
      controller = Samagotchi::CancellationController.new
      pace[:step] = 0.01
      watch = lambda {
        controller.cancel!(:user)
        "answered_on_child"
      }
      expect(finish(ask(approval, controller: controller, watch: watch))).to include(reason: "user")
    end
  end

  describe "the later questions of that turn" do
    before { leave_unanswered }

    it "aren't opened: the result has no id" do
      expect(finish(ask(second_approval))).to eq(not_shown)
      expect(requested).to eq([approval[:question]])
      expect(seen.last[:type]).to eq(:question_cancelled)
    end

    it "are shown when they have no limit (a cap), and its answer brings the approvals back" do
      asker = ask_open(cap)
      expect(finish(ask(second_approval))).to eq(not_shown)
      answer_open("Raise")
      expect(finish(asker).to_h).to include(selected: ["Raise"])
      third = ask_open(second_approval)
      answer_open("Deny")
      expect(finish(third).to_h).to include(selected: ["Deny"])
    end

    it "are shown, with the full time, while a person's message waits" do
      turn[:person_waiting] = true
      asker = ask_open(second_approval)
      expect(desk.pending.closes_after).to eq(1)
      answer_open("Allow once")
      expect(finish(asker).to_h).to include(selected: ["Allow once"])
    end

    it "are shown once the owner's message joined the turn" do
      expect(finish(ask(second_approval))).to eq(not_shown)
      desk.person_here
      asker = ask_open(second_approval)
      answer_open("Deny")
      finish(asker)
    end

    it "are shown after the owner dismissed a card" do
      asker = ask_open(cap)
      desk.cancel("dismissed", id: desk.pending.id)
      finish(asker)
      again = ask_open(second_approval)
      answer_open("Deny")
      expect(finish(again).to_h).to include(selected: ["Deny"])
    end

    it "are shown in the next turn" do
      turn[:id] = "turn-2"
      asker = ask_open(second_approval)
      answer_open("Deny")
      expect(finish(asker).to_h).to include(selected: ["Deny"])
    end
  end

  describe "the session's mark, which later turns read" do
    before { session.unattended = true }

    def saved_mark = Samagotchi::Session.load(session.id, state_dir: tmpdir).unattended

    it "is cleared, and saved so, by a person's answer" do
      asker = ask_open(approval)
      answer_open("Deny")
      finish(asker)
      expect([session.unattended, saved_mark]).to eq([nil, nil])
    end

    it "is cleared, and saved so, by a person's dismiss" do
      asker = ask_open(approval)
      desk.cancel("dismissed", id: desk.pending.id)
      finish(asker)
      expect([session.unattended, saved_mark]).to eq([nil, nil])
    end

    it "is cleared by a person's message that joined the turn" do
      desk.person_here
      expect(session.unattended).to be_nil
    end

    it "stays after a parent agent's answer or dismiss, a Stop and a question nobody answered" do
      asker = ask_open(approval)
      desk.answer(id: desk.pending.id, selected: ["Deny"], client_id: "cli:answer")
      finish(asker)
      asker = ask_open(approval)
      desk.cancel("dismissed", id: desk.pending.id, parent_agent: true)
      finish(asker)
      asker = ask_open(approval)
      desk.cancel("user")
      finish(asker)
      leave_unanswered
      expect([session.unattended, saved_mark]).to eq([true, true])
    end
  end

  describe "a question in line" do
    it "ends after the same time without having been shown; the open one stays, its turn is marked" do
      first = ask_open(cap)
      time_runs
      second = ask(second_approval)
      expect(finish(second)).to eq(not_shown)
      time_stands
      expect(finish(ask(approval))).to eq(not_shown)
      expect(first.thread).to be_alive
      answer_open("Stop")
      finish(first)
      expect(requested).to eq([cap[:question]])
    end

    it "has its full time from when it opens" do
      looks = 0
      # 2.5 s at a time, each seen by the waiting question before the next.
      pass = lambda { |seconds|
        (seconds / 2.5).to_i.times do
          before = looks
          pace[:now] += 2.5
          wait_for("a look") { looks > before }
        end
      }
      first = ask_open(cap)
      second = ask_behind(second_approval, watch: lambda {
        looks += 1
        nil
      })
      pass.call(50)
      answer_open("Stop")
      finish(first)
      wait_for("the approval open") { requested.last == second_approval[:question] }
      pass.call(50)
      expect(second.thread).to be_alive
      time_runs
      expect(finish(second)).to include(reason: "unanswered", id: String)
    end

    it "isn't opened when the one before it closed unanswered" do
      first = ask_open(approval)
      second = ask_behind(second_approval.merge(closes_after: 1000))
      time_runs
      expect(finish(first)).to include(reason: "unanswered", id: String)
      expect(finish(second)).to eq(not_shown)
      expect(requested).to eq([approval[:question]])
    end
  end

  describe "#request (the model's own question)" do
    let(:payload) { { question: "Which one?", options: %w[A B], multi_select: false, allow_freeform: false, closes_after: 1 } }

    it "tells the model that nobody answered, then that a later question wasn't asked" do
      time_runs
      first = JSON.parse(desk.request(payload))
      second = JSON.parse(desk.request(payload.merge(question: "And now?")))
      expect(first).to eq("unanswered" => true, "id" => seen.first[:pending_question][:id], "note" => described_class::UNANSWERED_NOTE)
      expect(second).to eq("unanswered" => true, "note" => described_class::NOT_ASKED_NOTE)
      expect(second["note"]).to include("the user was not asked")
      expect(requested).to eq(["Which one?"])
    end
  end

  it "logs a card that wasn't opened" do
    lines = []
    allow(Samagotchi::Log).to receive(:info) { |_c, name, **fields| lines << [name, fields] }
    leave_unanswered
    finish(ask(second_approval))
    expect(lines).to include(["question_not_opened", { kind: "approval", reason: "unanswered" }])
  end
end
