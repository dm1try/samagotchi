# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/question_desk"
require "samagotchi/session"
require "samagotchi/cancellation_controller"
require "samagotchi/guardrails/approval"

# Two askers at once: the turn's thread (an approval) and another one (an
# anytime command's ctx.ask_user). One question is open at a time, an answer
# reaches only the question it names, and the second one waits its turn.
RSpec.describe Samagotchi::QuestionDesk, "with two askers" do
  let(:tmpdir) { Dir.mktmpdir("question-line") }
  let(:seen) { [] }
  let(:notices) { [] }
  # What a spec does as an event goes out, on the emitting thread.
  let(:on_event) { [] }
  let(:controllers) { { default: nil } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w").tap { |s| s.save(state_dir: tmpdir) }
  end
  let(:desk) do
    described_class.new(session: -> { session }, state_dir: -> { tmpdir },
                        emit: lambda { |e|
                          on_event.each { |hook| hook.call(e) }
                          seen << e
                        },
                        cancel_controller: -> { Thread.current[:controller] || controllers[:default] },
                        interface: -> { :worker }, user_input: ->(_) {}, notify: ->(text) { notices << text })
  end
  let(:approval) do
    { question: "execute: git push", options: ["Allow once", "Deny"], multi_select: false, allow_freeform: true, kind: "approval",
      approval: { tool: "execute", scopes: ["once"] } }
  end
  let(:command) { { question: "Which colour?", options: %w[Red Blue], multi_select: false, allow_freeform: false, kind: "hook", hook: "paint" } }
  let(:continue_fields) do
    { kind: "continue", question: "Continue it?", options: %w[Continue Stop], multi_select: false, allow_freeform: true, limit: 3 }
  end

  before do
    stub_const("Samagotchi::QuestionDesk::WATCH_INTERVAL", 0.02)
    desk
  end

  after do
    @askers&.each { |t| t.kill.join }
    FileUtils.rm_rf(tmpdir)
  end

  QuestionLineAsker = Struct.new(:thread, :box) do
    def result = box[:result]
  end

  # Opens +fields+ on a thread of its own.
  def ask(fields, controller: nil, **opts)
    box = {}
    thread = Thread.new do
      Thread.current[:controller] = controller
      box[:result] = desk.open_question(fields, **opts)
    end
    thread.report_on_exception = false
    (@askers ||= []) << thread
    QuestionLineAsker.new(thread, box)
  end

  # Opens +fields+ and returns once its card went out.
  def ask_open(fields, **)
    asker = ask(fields, **)
    wait_for("#{fields[:question]} open") { requested.include?(fields[:question]) }
    asker
  end

  # Opens +fields+ behind the open question, and returns once it waits.
  def ask_behind(fields, **)
    asker = ask(fields, **)
    wait_for("#{fields[:question]} in line") { desk.waiting.positive? }
    asker
  end

  def requested = seen.select { |e| e[:type] == :question_requested }.map { |e| e[:pending_question][:question] }
  def closed = seen.select { |e| %i[question_answered question_cancelled].include?(e[:type]) }
  def saved = Samagotchi::Session.load(session.id, state_dir: tmpdir).pending_question

  def answer_open(fields, label)
    wait_for("#{fields[:question]} open") { requested.last == fields[:question] && desk.pending&.question == fields[:question] }
    desk.answer(id: desk.pending.id, selected: [label])
  end

  it "gives an answer to the question it names only, and opens the second question when the first closes" do
    first = ask_open(approval)
    second = ask(command)
    wait_for("the second question in line") { desk.waiting == 1 }
    expect(requested).to eq([approval[:question]])
    expect(desk.pending.question).to eq(approval[:question])
    expect(saved.question).to eq(approval[:question])

    answer_open(approval, "Deny")
    join!(first.thread, "the approval")
    expect(first.result.to_h).to include(selected: ["Deny"])

    answer_open(command, "Red")
    join!(second.thread, "the command's question")
    expect(second.result.to_h).to include(selected: ["Red"])
    expect(first.result.id).not_to eq(second.result.id)
    expect(desk.pending).to be_nil
    expect(saved).to be_nil
  end

  it "never allows an approval by the answer to a command's question" do
    second = ask_open(command)
    first = ask(approval)
    answer_open(command, "Red")
    join!(second.thread, "the command's question")
    answer_open(approval, "Deny")
    join!(first.thread, "the approval")

    expect(second.result.to_h).to include(selected: ["Red"], selected_indices: [0])
    expect(first.result.to_h).to include(selected: ["Deny"], selected_indices: [1])
  end

  it "cancels, dismisses and watch-closes only the open question" do
    first = ask_open(approval)
    second = ask_behind(command)
    desk.cancel("dismissed", id: desk.pending.id)
    join!(first.thread, "the approval")
    expect(first.result).to include(error: "no answer")

    wait_for("the command's question open") { requested.last == command[:question] }
    third = ask_behind(approval.merge(question: "execute: rm"), watch: -> {})
    expect(second.thread).to be_alive
    answer_open(command, "Blue")
    join!(second.thread, "the command's question")
    expect(second.result.to_h).to include(selected: ["Blue"])
    answer_open({ question: "execute: rm" }, "Allow once")
    join!(third.thread, "the third question")
  end

  it "announces and saves each close before the next question opens" do
    # The first question's end takes its time to go out, wherever it is sent from.
    on_event << ->(e) { sleep 0.03 if %i[question_cancelled question_answered].include?(e[:type]) } # sleep-ok: a slow emit
    first = ask_open(approval)
    second = ask_behind(command)
    desk.cancel("dismissed", id: desk.pending.id)
    join!(first.thread, "the approval")
    wait_for("the command's question open") { requested.last == command[:question] }

    expect(seen.map { |e| e[:type] }).to eq(%i[question_requested question_cancelled question_requested])
    expect(saved.question).to eq(command[:question])
    answer_open(command, "Red")
    join!(second.thread, "the command's question")
  end

  it "asks in the order they came" do
    first = ask_open(approval)
    others = %w[a b c].each_with_index.map do |name, i|
      asker = ask(command.merge(question: name))
      wait_for("#{name} in line") { desk.waiting == i + 1 }
      asker
    end
    answer_open(approval, "Deny")
    %w[a b c].each { |name| answer_open({ question: name }, "Red") }
    [first, *others].each { |a| join!(a.thread, "every question") }
    expect(requested).to eq([approval[:question], "a", "b", "c"])
  end

  describe "a question that waits its turn" do
    it "ends, with no card, when its own turn is stopped, and leaves the open one alone" do
      first = ask_open(command)
      controller = Samagotchi::CancellationController.new
      second = ask_behind(approval, controller: controller)
      controller.cancel!(:user)
      join!(second.thread, "the stopped turn's approval")

      expect(second.result).to eq(error: "cancelled", reason: "user")
      expect(requested).to eq([command[:question]])
      expect(first.thread).to be_alive
      answer_open(command, "Red")
      join!(first.thread, "the command's question")
      expect(first.result.to_h).to include(selected: ["Red"])
    end

    it "ends by the turn it was asked in, also when that turn is gone before it looks" do
      turn = Samagotchi::CancellationController.new
      controllers[:default] = turn
      first = ask_open(approval)
      second = ask_behind(command)
      turn.cancel!(:user)
      controllers[:default] = nil
      [first, second].each { |a| join!(a.thread, "both questions") }

      expect(first.result).to include(error: "cancelled", reason: "user")
      expect(second.result).to eq(error: "cancelled", reason: "user")
      expect(requested).to eq([approval[:question]])
    end

    it "ends when the worker leaves" do
      first = ask_open(approval)
      second = ask_behind(command)
      desk.leave
      join!(second.thread, "the waiting question")

      expect(second.result).to eq(error: "cancelled", reason: "worker_left")
      expect(first.thread).to be_alive
      expect(desk.pending.question).to eq(approval[:question])
    end

    it "ends by its watch (a relayed approval answered on the child), never shown" do
      first = ask_open(command)
      over = false
      second = ask_behind(approval, watch: -> { over ? "answered_on_child" : nil })
      over = true
      join!(second.thread, "the relayed approval")

      expect(second.result).to eq(error: "cancelled", reason: "answered_on_child")
      answer_open(command, "Red")
      join!(first.thread, "the command's question")
      expect(requested).to eq([command[:question]])
    end

    it "gives up its place when its thread is killed" do
      first = ask_open(approval)
      second = ask_behind(command)
      second.thread.kill.join
      expect(desk.waiting).to eq(0)
      answer_open(approval, "Deny")
      join!(first.thread, "the approval")
    end
  end

  it "frees the desk when the open question's thread is killed, and closes its card" do
    first = ask_open(approval)
    id = desk.pending.id
    second = ask_behind(command)
    first.thread.kill.join
    expect(closed).to eq([{ type: :question_cancelled, id: id, reason: "asker_gone" }])
    answer_open(command, "Red")
    join!(second.thread, "the command's question")
    expect(second.result.to_h).to include(selected: ["Red"])
  end

  it "takes an answer given from the asking thread itself, as the card goes out" do
    on_event << ->(e) { desk.answer(id: e[:pending_question][:id], selected: ["Red"]) if e[:type] == :question_requested }
    expect(desk.open_question(command).to_h).to include(selected: ["Red"])
  end

  describe "telling the owner that an approval waits" do
    before { stub_const("Samagotchi::QuestionDesk::LINE_NOTICE_AFTER", 0.05) }

    it "says so once, however long it waits" do
      first = ask_open(command)
      looks = 0
      second = ask_behind(approval, watch: lambda {
        looks += 1
        nil
      })
      wait_for("the notice") { notices.any? }
      told = looks
      wait_for("more looks") { looks > told + 3 }
      expect(notices).to eq([Samagotchi::QuestionDesk::LINE_NOTICE])
      answer_open(command, "Red")
      join!(first.thread, "the command's question")
      answer_open(approval, "Deny")
      join!(second.thread, "the approval")
      expect(notices.size).to eq(1)
    end

    it "says nothing of a command's question in line" do
      first = ask_open(approval)
      looks = 0
      second = ask_behind(command, watch: lambda {
        looks += 1
        nil
      })
      wait_for("some looks") { looks > 6 }
      expect(notices).to be_empty
      answer_open(approval, "Deny")
      answer_open(command, "Red")
      [first, second].each { |a| join!(a.thread, "both questions") }
    end
  end

  it "tells nobody of an approval that waits under a second" do
    first = ask_open(command)
    looks = 0
    second = ask_behind(approval, watch: lambda {
      looks += 1
      nil
    })
    wait_for("some looks") { looks > 3 }
    answer_open(command, "Red")
    answer_open(approval, "Deny")
    [first, second].each { |a| join!(a.thread, "both questions") }
    expect(notices).to be_empty
  end

  describe "after the worker began to leave" do
    it "doesn't save the session when the open question's thread is killed (a stop's status stands)" do
      first = ask_open(approval)
      desk.leave
      first.thread.kill.join
      expect(saved.question).to eq(approval[:question])
      expect(closed).to be_empty
    end

    it "opens no question" do
      desk.leave
      asker = ask(approval)
      join!(asker.thread, "the approval")
      expect(asker.result).to eq(error: "cancelled", reason: "worker_left")
      expect(seen).to be_empty
    end

    it "neither offers a set-aside standing question again nor posts one" do
      desk.post(continue_fields, on_answer: ->(_answer, client_id:) {})
      first = ask_open(approval)
      desk.leave
      answer_open(approval, "Deny")
      join!(first.thread, "the approval")
      expect(desk.pending).to be_nil
      expect(desk.post(continue_fields, on_answer: ->(_answer, client_id:) {})).to be_nil
      expect(requested).to eq(["Continue it?", approval[:question]])
    end
  end

  describe "a question asked from inside the announcement of a dismiss" do
    # Dismisses the open question on a thread of its own; a listener asks
    # +fields+ on that thread before the close is announced to the end.
    def dismiss_and_ask(fields)
      box = {}
      on_event << ->(e) { box[:result] ||= desk.open_question(fields) if e[:reason] == "dismissed" }
      thread = Thread.new { desk.cancel("dismissed", id: desk.pending.id) }
      (@askers ||= []) << thread
      QuestionLineAsker.new(thread, box)
    end

    it "opens: the dismissed question doesn't wait for the one that waits on it" do
      first = ask_open(approval)
      dismiss = dismiss_and_ask(command)
      answer_open(command, "Red")
      [first, dismiss].each { |a| join!(a.thread, "both questions") }
      expect(dismiss.result.to_h).to include(selected: ["Red"])
    end

    it "opens after one that was in line before it" do
      first = ask_open(approval)
      second = ask_behind(command)
      dismiss = dismiss_and_ask(command.merge(question: "Which size?"))
      answer_open(command, "Red")
      answer_open({ question: "Which size?" }, "Blue")
      [first, second, dismiss].each { |a| join!(a.thread, "every question") }
      expect(dismiss.result.to_h).to include(selected: ["Blue"])
    end
  end

  it "refuses a question asked by the thread that waits on one, instead of blocking it forever" do
    inner = nil
    first = ask_open(approval, watch: lambda {
      inner ||= desk.open_question(command)
      nil
    })
    wait_for("the inner question back") { inner }
    expect(inner).to eq(error: "cancelled", reason: "nested")
    answer_open(approval, "Deny")
    join!(first.thread, "the approval")
    expect(first.result.to_h).to include(selected: ["Deny"])
  end

  it "asks through a sync handler one at a time" do
    inside = 0
    most = 0
    desk.sync_handler = lambda do |pending|
      most = [most, inside += 1].max
      sleep 0.02 # sleep-ok: a slow handler
      inside -= 1
      { selected: [pending[:options].last], selected_indices: [1] }
    end
    askers = [ask(approval), ask(command)]
    askers.each { |a| join!(a.thread, "both questions") }

    expect(most).to eq(1)
    expect(askers.map { |a| a.result.selected }).to eq([["Deny"], ["Blue"]])
  end

  describe "a standing question" do
    let(:standing) { ->(_answer, client_id:) {} }

    it "comes back once, after every question that waited" do
      desk.post(continue_fields, on_answer: standing)
      first = ask_open(approval)
      second = ask_behind(command)
      answer_open(approval, "Deny")
      join!(first.thread, "the approval")
      answer_open(command, "Red")
      join!(second.thread, "the command's question")

      expect(requested).to eq(["Continue it?", approval[:question], command[:question], "Continue it?"])
      expect(desk.pending.kind).to eq("continue")
      expect(saved.kind).to eq("continue")
    end

    it "comes back when the last one leaves the line unasked" do
      desk.post(continue_fields, on_answer: standing)
      first = ask_open(approval)
      controller = Samagotchi::CancellationController.new
      second = ask_behind(command, controller: controller)
      controller.cancel!(:user)
      join!(second.thread, "the waiting question")
      expect(desk.pending.question).to eq(approval[:question])
      answer_open(approval, "Deny")
      join!(first.thread, "the approval")
      expect(desk.pending.kind).to eq("continue")
    end

    it "isn't lost when posted again while a question waits that never opens" do
      controller = Samagotchi::CancellationController.new
      asker = nil
      # S goes out slowly; a question comes in line behind it, S is posted
      # again as T, then the waiting one is stopped.
      on_event << lambda { |e|
        next unless e[:standing] && asker.nil?

        asker = ask(approval, controller: controller)
        wait_for("the approval in line") { desk.waiting == 1 }
        poster = Thread.new { desk.post(continue_fields.merge(question: "Continue T?"), on_answer: standing) }
        join!(poster, "the second post")
        controller.cancel!(:user)
        join!(asker.thread, "the stopped approval")
      }
      desk.post(continue_fields, on_answer: standing)
      expect(requested).to include("Continue T?")
      expect(requested).not_to include(approval[:question])
      expect(desk.pending.question).to eq("Continue T?")
    end

    it "comes back only after a dismissed question's close went out" do
      desk.post(continue_fields, on_answer: standing)
      first = ask_open(approval)
      on_event << ->(e) { sleep 0.03 if e[:reason] == "dismissed" } # sleep-ok: a slow emit
      desk.cancel("dismissed", id: desk.pending.id)
      join!(first.thread, "the approval")
      expect(seen.last(2).map { |e| e[:type] }).to eq(%i[question_cancelled question_requested])
    end

    it "is out of the session file before it is announced superseded" do
      desk.post(continue_fields, on_answer: standing)
      at_close = []
      on_event << ->(e) { at_close << saved if e[:reason] == "superseded" }
      first = ask_open(approval)
      expect(at_close).to eq([nil])
      answer_open(approval, "Deny")
      join!(first.thread, "the approval")
    end

    it "is announced before a question opened meanwhile takes its place" do
      asker = nil
      on_event << lambda { |e|
        next unless e[:standing] && asker.nil?

        asker = ask(approval)
        sleep 0.03 # sleep-ok: a slow emit
      }
      desk.post(continue_fields, on_answer: standing)
      answer_open(approval, "Deny")
      join!(asker.thread, "the approval")

      expect(seen.first(3).map { |e| [e[:type], e[:reason]] })
        .to eq([[:question_requested, nil], [:question_cancelled, "superseded"], [:question_requested, nil]])
    end

    it "has its answer announced and saved before the next question opens" do
      on_event << ->(e) { sleep 0.03 if e[:type] == :question_answered } # sleep-ok: a slow emit
      id = desk.post(continue_fields, on_answer: standing).id
      asker = nil
      on_event.unshift(->(e) { asker ||= ask(approval) if e[:type] == :question_answered })
      desk.answer(id: id, selected: ["Stop"])
      wait_for("the approval open") { requested.last == approval[:question] }

      expect(seen.map { |e| e[:type] }).to eq(%i[question_requested question_answered question_requested])
      expect(saved.question).to eq(approval[:question])
      answer_open(approval, "Deny")
      join!(asker.thread, "the approval")
    end
  end
end
