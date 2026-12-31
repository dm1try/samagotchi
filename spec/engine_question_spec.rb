# frozen_string_literal: true

require "timeout"
require "support/test_backend"

require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/guardrails/parent_approvals"
require "support/thinking_off"

# Covers the cross-thread ask_user_question path used by the Web UI / Bridge:
# Engine#request_question blocks the turn thread until Engine#answer_question
# is called from another thread (or the turn is cancelled).
RSpec.describe "Engine ask_user_question (cross-thread path)" do
  include_context "thinking off"

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:client) { test_client }

  let(:payload) do
    {
      question: "Which option?",
      options: %w[Cats Dogs],
      header: "Pet preference",
      multi_select: false,
      allow_freeform: false
    }
  end

  def build_engine(session: nil)
    engine = Samagotchi::Engine.new(client: client)
    engine.session = session if session
    engine
  end

  # Runs request_question on a turn-like thread and yields the engine so the
  # caller can answer from "the UI thread" once the question event arrives.
  def request_in_background(engine, payload)
    events = []
    engine.subscribe(observer: ->(e) { events << e })
    result_box = {}
    turn_thread = Thread.new do
      result_box[:result] = engine.request_question(payload)
    rescue StandardError => e
      result_box[:error] = e
    end
    turn_thread.report_on_exception = false
    # Wait until the question is pending and question_requested is emitted
    # (QuestionDesk#publish sets the pending question before it emits).
    wait_for("the pending question and its question_requested event", interval: 0.005) do
      engine.pending_question && events.any? { |e| e[:type] == :question_requested }
    end
    [turn_thread, result_box, events]
  end

  # The gate's approval on the turn's thread and an anytime command's
  # ctx.ask_user on its own: the command's answer never allows the call.
  describe "an approval and an anytime command's question at once" do
    let(:base) { File.realpath(Dir.mktmpdir("two-askers")) }
    let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: base) }
    let(:engine) { build_engine(session: session).tap { |e| e.interface = :worker } }
    let(:requested) { [] }

    before { engine.subscribe(observer: ->(e) { requested << e[:pending_question] if e[:type] == :question_requested }) }

    after { FileUtils.rm_rf(base) }

    def verdict_for
      verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute", content: "git push origin main" })
      verdict.ask!("pushes commits", rule: "git-push", source: "config", scopes: %w[once])
      verdict.context = Samagotchi::Guardrails::Context.new(cwd: base, session_id: session.id)
      verdict.targets = Samagotchi::Guardrails::Targets.for(verdict.call, verdict.context)
      verdict
    end

    def command_asks(box)
      engine.spawn_anytime("/paint") do
        box[:answer] = engine.running_anytime do
          engine.send(:hook_ask_user, Samagotchi::HookQuestion.new(question: "Which colour?", options: %w[Red Blue], header: nil,
                                                                   allow_freeform: false, hook: "paint"))
        end
      end
    end

    def wait_open(kind)
      wait_for("the #{kind} question open") { requested.last&.fetch(:kind) == kind && engine.pending_question&.kind == kind }
      engine.pending_question.id
    end

    it "keeps the approval's card up and allows the call only by the approval's own answer" do
      verdict = verdict_for
      turn = Thread.new { engine.request_approval(verdict) }
      approval = wait_open("approval")
      box = {}
      command = command_asks(box)
      wait_for("the second question in line") { engine.question_desk.waiting == 1 }
      expect(engine.pending_question.id).to eq(approval)

      # What waits holds nothing: the snapshot and another command go on.
      expect(engine.session_state_snapshot[:pending_question][:id]).to eq(approval)
      other = Thread::Queue.new
      engine.spawn_anytime("/help") { other << :ran }
      expect(SpecWaiting.pop!(other, "another command")).to eq(:ran)

      engine.answer_question(id: approval, selected: ["Deny"])
      join!(turn, "the approval")
      engine.answer_question(id: wait_open("hook"), selected: ["Red"])
      join!(command, "the command")
      expect(verdict).to be_deny
      expect(box[:answer]).to include(selected: ["Red"])
    end

    it "shows the owner a line when the approval waits behind the command's question" do
      stub_const("Samagotchi::QuestionDesk::WATCH_INTERVAL", 0.02)
      stub_const("Samagotchi::QuestionDesk::LINE_NOTICE_AFTER", 0.05)
      lines = []
      engine.subscribe(observer: ->(e) { lines << e if e[:type] == :hook_notice })
      command = command_asks({})
      colour = wait_open("hook")
      turn = Thread.new { engine.request_approval(verdict_for) }
      wait_for("the notice") { lines.any? }
      expect(lines.first).to include(hook: "guardrails", level: :info, text: Samagotchi::QuestionDesk::LINE_NOTICE)
      engine.answer_question(id: colour, selected: ["Red"])
      engine.answer_question(id: wait_open("approval"), selected: ["Deny"])
      [command, turn].each { |t| join!(t, "both askers") }
      expect(lines.size).to eq(1)
    end

    it "asks the approval after the command's question, whose first option allows nothing" do
      box = {}
      command = command_asks(box)
      colour = wait_open("hook")
      verdict = verdict_for
      turn = Thread.new { engine.request_approval(verdict) }
      wait_for("the second question in line") { engine.question_desk.waiting == 1 }
      engine.answer_question(id: colour, selected: ["Red"])
      join!(command, "the command")
      engine.answer_question(id: wait_open("approval"), selected: ["Deny"])
      join!(turn, "the approval")
      expect(verdict).to be_deny
    end

    it "ends an init task's question with its task, not with a turn" do
      engine.add_init_task(bundle: "b", label: "Setup", plugin_label: "b", provides_tools: false, quiet: true, timeout: 30) do
        @setup = engine.send(:hook_ask_user, Samagotchi::HookQuestion.new(question: "Go?", options: %w[Yes No], header: nil,
                                                                          allow_freeform: false, hook: "b")).inspect
      end
      engine.start_init_tasks!
      wait_open("hook")
      engine.instance_variable_get(:@plugin_tasks).tasks.first.cancel.cancel!(:reload)
      wait_for("the task's question ended") { @setup }
      expect(@setup).to eq("nil")
      expect(engine.pending_question).to be_nil
    end

    it "ends the command's waiting question when the worker leaves" do
      turn = Thread.new { engine.request_approval(verdict_for) }
      approval = wait_open("approval")
      box = {}
      command = command_asks(box)
      wait_for("the command's question in line") { engine.question_desk.waiting == 1 }
      engine.shutdown
      expect(command).not_to be_alive
      expect(box).to eq(answer: nil)
      engine.answer_question(id: approval, selected: ["Deny"])
      join!(turn, "the approval")
    end
  end

  describe "Engine#request_question / #answer_question" do
    it "emits question_requested with the normalized pending payload" do
      engine = build_engine
      turn_thread, result_box, events = request_in_background(engine, payload)

      pending = engine.pending_question
      expect(pending).not_to be_nil
      expect(pending.question).to eq("Which option?")
      expect(pending.options).to eq(%w[Cats Dogs])
      expect(pending.header).to eq("Pet preference")
      expect(pending.multi_select).to be(false)
      expect(pending.status).to eq("pending")
      expect(pending.id).to be_a(String)

      requested = events.find { |e| e[:type] == :question_requested }
      expect(requested).not_to be_nil
      expect(requested[:pending_question][:id]).to eq(pending.id)
      # The Bridge's /state frame takes the event's Hash, not the value.
      expect(requested[:pending_question]).to eq(pending.to_h)
      expect(engine.session_state_snapshot[:pending_question]).to eq(pending.to_h)

      engine.answer_question(id: pending.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
      expect(result_box[:error]).to be_nil
    end

    it "hands the desk the running turn's limit for the model's question; none in a one-turn run, which asks nobody" do
      engine = build_engine
      asked = []
      allow(engine.question_desk).to receive(:request) { |given| asked << given[:closes_after] }
      allow(engine).to receive(:question_asked) { |_kind, fields| fields }
      unattended = Samagotchi::TurnContext.none(unattended: true)
      ask = lambda do |turn, interface = :worker|
        allow(engine).to receive(:turn_context).and_return(turn)
        engine.interface = interface
        engine.request_question(payload)
      end

      ask.call(unattended)
      ask.call(unattended.with(unattended: false))
      ask.call(nil)
      ask.call(unattended, :non_interactive)

      expect(asked).to eq([30, nil, nil, nil])
    end

    it "closes the running turn's question when nobody answers, doesn't open the next, and opens it once a person is there" do
      engine = build_engine
      engine.interface = :worker
      waiting = false
      allow(Samagotchi::UnansweredLimit).to receive(:minutes).and_return(0.0005)
      allow(engine).to receive_messages(turn_context: Samagotchi::TurnContext.none(unattended: true).with(id: "t1"))
      allow(engine).to receive(:input_waiting?).with(person: true) { waiting }
      events = []
      engine.subscribe(observer: ->(e) { events << e[:type] if e[:type].to_s.start_with?("question_") })

      expect(JSON.parse(engine.request_question(payload))).to include("unanswered" => true, "id" => String)
      expect(JSON.parse(engine.request_question(payload)).keys).to eq(%w[unanswered note])
      expect(events).to eq(%i[question_requested question_cancelled])
      waiting = true
      engine.request_question(payload)
      waiting = false
      expect(JSON.parse(engine.request_question(payload))).not_to have_key("id")
      engine.person_here
      engine.request_question(payload)
      expect(events.count(:question_requested)).to eq(3)
    end

    it "opens a validated call with wire control tokens stripped from question, options, and header" do
      engine = build_engine
      dirty = payload.merge(
        question: "<|channel|>Which option?<|",
        options: ["|>Cats<|", "|>Dogs<|"],
        header: "<|tool_call|>Pet preference|>"
      )
      turn_thread, result_box, _events = request_in_background(engine, Samagotchi::Tools::AskUserQuestion.validate(dirty))

      pending = engine.pending_question
      expect(pending.question).to eq("Which option?")
      expect(pending.options).to eq(%w[Cats Dogs])
      expect(pending.header).to eq("Pet preference")

      engine.answer_question(id: pending.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
      expect(result_box[:error]).to be_nil
    end

    it "persists pending_question to the session and clears it after answering" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
      allow(session).to receive(:save)
      engine = build_engine(session: session)
      turn_thread, _result_box, _events = request_in_background(engine, payload)

      expect(session.pending_question).not_to be_nil
      expect(session.pending_question.question).to eq("Which option?")

      engine.answer_question(id: session.pending_question.id, selected: ["Dogs"])
      join!(turn_thread, "the question's turn")
      expect(session.pending_question).to be_nil
    end

    it "saves the question into the engine's session state dir (the file the hub watches)" do
      state_dir = Dir.mktmpdir("engine-question-state")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
      engine = build_engine(session: session)
      engine.session_state_dir = state_dir
      turn_thread, = request_in_background(engine, payload)

      # The question is saved right after it is set: wait for the file, not just the engine.
      on_disk = nil
      wait_for("the question saved in the session") do
        on_disk = Samagotchi::Session.load(session.id, state_dir: state_dir)
        on_disk.pending_question
      rescue ArgumentError
        nil
      end
      expect(on_disk.pending_question.id).to eq(engine.pending_question.id)

      engine.answer_question(id: engine.pending_question.id, selected: ["Dogs"])
      join!(turn_thread, "the question's turn")
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).pending_question).to be_nil
    ensure
      FileUtils.rm_rf(state_dir) if state_dir
    end

    it "brings an archived session back to the lists: a human answered" do
      state_dir = Dir.mktmpdir("engine-question-archive")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
      session.save(state_dir: state_dir)
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      engine = build_engine(session: session)
      engine.session_state_dir = state_dir
      allow(session).to receive(:save)
      turn_thread, = request_in_background(engine, payload)

      engine.answer_question(id: engine.pending_question.id, selected: ["Dogs"])
      join!(turn_thread, "the question's turn")

      expect(Samagotchi::ArchiveStore.archived?(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))).to be(false)
    ensure
      FileUtils.rm_rf(state_dir) if state_dir
    end

    it "blocks until answer_question is called from another thread and returns answer JSON" do
      engine = build_engine
      turn_thread, result_box, events = request_in_background(engine, payload)
      qid = engine.pending_question.id

      engine.answer_question(id: qid, selected: ["Dogs"], freeform: nil)
      join!(turn_thread, "the question's turn")

      expect(result_box[:error]).to be_nil
      answer = JSON.parse(result_box[:result])
      expect(answer["id"]).to eq(qid)
      expect(answer["selected"]).to eq(["Dogs"])
      expect(answer["freeform"]).to be_nil
      expect(answer["selected_indices"]).to eq([1])

      answered = events.find { |e| e[:type] == :question_answered }
      expect(answered).not_to be_nil
      expect(answered[:id]).to eq(qid)
    end

    it "returns a cancelled error payload when the turn is cancelled while pending" do
      engine = build_engine
      ctrl = Samagotchi::Client::CancellationController.new
      engine.turn_state.begin!(controller: ctrl, sink: nil)

      events = []
      engine.subscribe(observer: ->(e) { events << e })
      result_box = {}
      turn_thread = Thread.new do
        result_box[:result] = engine.request_question(payload)
      end
      turn_thread.report_on_exception = false
      wait_for("the pending question", interval: 0.005) { engine.pending_question }

      ctrl.cancel!(:user)
      join!(turn_thread, "the question's turn")

      answer = JSON.parse(result_box[:result])
      expect(answer["error"]).to eq("cancelled")
      expect(answer["reason"]).to eq("user")
      expect(engine.pending_question).to be_nil

      cancelled = events.find { |e| e[:type] == :question_cancelled }
      expect(cancelled).not_to be_nil
    end

    # Bridge#handle_snapshot holds the event lock and reads the pending
    # question; the cancelled turn announces :question_cancelled, which needs
    # the event lock. Neither may hold the question lock while waiting.
    it "doesn't deadlock when a cancelled question races a snapshot taken with the event log held" do
      engine = build_engine
      ctrl = Samagotchi::Client::CancellationController.new
      engine.turn_state.begin!(controller: ctrl, sink: nil)
      result_box = {}
      turn_thread = Thread.new { result_box[:result] = engine.request_question(payload) }
      turn_thread.report_on_exception = false
      wait_for("the pending question", interval: 0.005) { engine.pending_question }

      held = Queue.new
      go = Queue.new
      state_box = {}
      bridge_thread = Thread.new do
        engine.synchronize_events do
          held << true
          go.pop
          state_box[:state] = engine.session_state_snapshot
        end
      end
      bridge_thread.report_on_exception = false
      held.pop

      ctrl.cancel!(:user)
      # The turn thread wakes and parks on the event lock, announcing the cancel.
      parked = wait_until(timeout: 2.0, interval: 0.005) do
        Array(turn_thread.backtrace).any? { |l| l.include?("session_observer.rb") && l.include?("notify") }
      end
      raise "turn thread never reached SessionObserver#notify" unless parked

      go << true

      begin
        expect(bridge_thread.join(2)).not_to be_nil, "the snapshot deadlocked on the question lock"
        expect(turn_thread.join(2)).not_to be_nil
      ensure
        [bridge_thread, turn_thread].each { |t| t.kill if t.alive? }
      end
      expect(state_box[:state][:pending_question]).to be_nil
      expect(JSON.parse(result_box[:result])["error"]).to eq("cancelled")
    end

    it "cancel_question names the question it cancelled, and announces nothing with none pending" do
      engine = build_engine
      events = []
      engine.subscribe(observer: ->(e) { events << e })
      engine.cancel_question("user")
      expect(events.map { |e| e[:type] }).not_to include(:question_cancelled)

      turn_thread = Thread.new { engine.request_question(payload) }
      turn_thread.report_on_exception = false
      wait_for("the pending question", interval: 0.005) { engine.pending_question }
      id = engine.pending_question.id

      engine.cancel_question("user")
      join!(turn_thread, "the question's turn")

      cancelled = events.select { |e| e[:type] == :question_cancelled }
      expect(cancelled.map { |e| e.slice(:id, :reason) }).to eq([{ id: id, reason: "user" }])
    end
  end

  # A --non-interactive one-shot answers on the turn thread itself, through a sync handler.
  describe "a synchronous handler (a one-shot)" do
    it "returns the answer the handler recorded and announces it" do
      engine = build_engine
      events = []
      engine.subscribe(observer: ->(e) { events << e })
      engine.set_question_sync_handler do |pending|
        engine.answer_question(id: pending[:id], selected: ["Cats"])
        nil
      end
      answer = JSON.parse(engine.request_question(payload))
      expect(answer).to include("selected" => ["Cats"], "selected_indices" => [0])
      expect(engine.pending_question).to be_nil
      expect(events.map { |e| e[:type] }).to eq(%i[question_requested question_answered])
    end

    it "says the user dismissed it (not an error) when the handler records nothing" do
      engine = build_engine
      engine.set_question_sync_handler { |_pending| nil }
      answer = JSON.parse(engine.request_question(payload))
      expect(answer).not_to have_key("error")
      expect(answer).to include("dismissed" => true)
      expect(answer["note"]).to include("dismissed the question without answering", "Don't do what you asked about")
      expect(engine.pending_question).to be_nil
    end
  end

  describe "Engine#open_question" do
    it "carries extra keys through to pending_question and returns the answer hash" do
      engine = build_engine
      result = nil
      thread = Thread.new do
        result = engine.open_question(question: "Run it?", options: %w[Yes No], kind: "approval",
                                      approval: { tool: "execute" })
      end
      wait_for("the pending question", interval: 0.005) { engine.pending_question }
      pending = engine.pending_question
      expect(pending).to have_attributes(kind: "approval", approval: { tool: "execute" }, status: "pending")
      engine.answer_question(id: pending.id, selected: ["No"])
      join!(thread, "the question")
      expect(result.to_h).to include(id: pending.id, selected: ["No"], selected_indices: [1])
    end

    it "shows the question text as given (no wire-token stripping)" do
      engine = build_engine
      engine.set_question_sync_handler { |_pending| nil }
      seen = nil
      engine.subscribe(observer: ->(e) { seen = e[:pending_question] if e[:type] == :question_requested })
      engine.open_question(question: "echo '<|x|>'", options: %w[Yes No])
      expect(seen[:question]).to eq("echo '<|x|>'")
    end
  end

  describe "the relay peer (Peers#relay)" do
    it "is there for a worker's Engine and opens questions on its own desk, watch included" do
      engine = build_engine
      engine.interface = :worker
      relay = engine.instance_variable_get(:@tool_host).services.peers.relay
      expect(relay.interface).to eq(:worker)

      result = nil
      thread = Thread.new { result = relay.open_question({ question: "Allow?", options: %w[Yes No] }, watch: -> { "child_gone" }) }
      join!(thread, "the question")
      expect(result).to include(error: "cancelled", reason: "child_gone")
    end

    it "is nil for an Engine that isn't a worker's, or answers through a sync handler" do
      engine = build_engine
      engine.interface = :non_interactive
      expect(engine.relay_peer).to be_nil
      engine.interface = :worker
      engine.set_question_sync_handler { |_| nil }
      expect(engine.relay_peer).to be_nil
      expect(Samagotchi::Tools::Peers.new(session_id: "s").relay).to be_nil
    end
  end

  # A parent agent's answer (chi answer, marked cli:answer) to an approval
  # gets no more than guardrails.parent_answers allows, by the WORKER's
  # config: the check runs again here, against the question pending now.
  describe "a parent's answer to an approval (client_id cli:answer)" do
    let(:approval_fields) do
      { question: "execute: echo hi", options: ["Allow once", "Allow this call for the session", "Deny"],
        header: "Approve tool call?", multi_select: false, allow_freeform: true, kind: "approval",
        approval: { tool: "execute", scopes: %w[once session] } }
    end
    let(:parent) { Samagotchi::ClientId::CLI_ANSWER }

    def open_approval(engine, fields = approval_fields)
      result = {}
      thread = Thread.new { result[:answer] = engine.open_question(fields) }
      wait_for("the pending question", interval: 0.005) { engine.pending_question }
      [thread, result, engine.pending_question.id]
    end

    def setting(value)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return(value)
    end

    it "refuses every allow under standard, leaves the question open, and the user can still allow it" do
      setting("standard")
      engine = build_engine
      thread, result, qid = open_approval(engine)
      { "Allow once" => :permit, "Allow this call for the session" => :permit_wide }.each do |label, reason|
        expect { engine.answer_question(id: qid, selected: [label], freeform: "go", client_id: parent) }
          .to raise_error(Samagotchi::QuestionDesk::Refused) { |e| expect(e.reason).to eq(reason) }
      end
      expect(engine.pending_question).to have_attributes(id: qid, status: "pending")

      engine.answer_question(id: qid, selected: ["Allow this call for the session"])
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [1])
    end

    it "takes a deny from a parent: the Deny option, text alone" do
      setting("standard")
      engine = build_engine
      thread, result, qid = open_approval(engine)
      engine.answer_question(id: qid, selected: [], freeform: "no", client_id: parent)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [], freeform: "no")

      thread, result, qid = open_approval(engine)
      engine.answer_question(id: qid, selected: ["Deny"], client_id: parent)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [2])
    end

    it "under soft takes Allow once by its scope, never a wider one" do
      setting("soft")
      engine = build_engine
      thread, result, qid = open_approval(engine)
      expect { engine.answer_question(id: qid, selected: ["Allow this call for the session"], client_id: parent) }
        .to raise_error(Samagotchi::QuestionDesk::Refused) { |e| expect(e.reason).to eq(:permit_wide) }
      engine.answer_question(id: qid, selected: ["Allow once"], client_id: parent)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [0])
    end

    it "refuses even Allow once under soft on chi's own config (the user's alone)" do
      setting("soft")
      engine = build_engine
      fields = approval_fields.merge(approval: { tool: "write", rule: "chi-config", source: "core", scopes: %w[once session] })
      thread, result, qid = open_approval(engine, fields)
      expect { engine.answer_question(id: qid, selected: ["Allow once"], client_id: parent) }
        .to raise_error(Samagotchi::QuestionDesk::Refused) { |e| expect(e.reason).to eq(:user_only) }
      engine.answer_question(id: qid, selected: ["Allow once"])
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [0])
    end

    it "fails closed on an approval without scopes: only Deny" do
      setting("soft")
      engine = build_engine
      thread, result, qid = open_approval(engine, approval_fields.merge(approval: { tool: "execute" }))
      expect { engine.answer_question(id: qid, selected: ["Allow once"], client_id: parent) }
        .to raise_error(Samagotchi::QuestionDesk::Refused)
      engine.answer_question(id: qid, selected: ["Deny"], client_id: parent)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [2])
    end

    it "leaves the model's and hooks' questions, and other clients, alone" do
      setting("standard")
      engine = build_engine
      thread, result, qid = open_approval(engine, payload.merge(kind: "hook"))
      engine.answer_question(id: qid, selected: ["Cats"], client_id: parent)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected: ["Cats"])

      thread, result, qid = open_approval(engine)
      engine.answer_question(id: qid, selected: ["Allow this call for the session"], client_id: "web:tab1")
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [1])
    end

    it "checks the question pending now: a stale id is not pending, whatever it asked" do
      setting("soft")
      engine = build_engine
      thread, _, qid = open_approval(engine)
      engine.answer_question(id: qid, selected: ["Deny"])
      join!(thread, "the question")
      thread, result, = open_approval(engine)
      expect { engine.answer_question(id: qid, selected: ["Allow once"], client_id: parent) }
        .to raise_error(Samagotchi::Engine::QuestionNotPending)
      engine.cancel_question("user")
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(error: "no answer")
    end
  end

  describe "Engine#answer_question validation" do
    it "raises when there is no pending question" do
      engine = build_engine
      expect { engine.answer_question(id: "q-1", selected: ["A"]) }
        .to raise_error(ArgumentError, /no pending question/)
    end

    it "raises on id mismatch" do
      engine = build_engine
      turn_thread, _box, _events = request_in_background(engine, payload)
      expect { engine.answer_question(id: "wrong-id", selected: ["Cats"]) }
        .to raise_error(ArgumentError, /id mismatch/)
      engine.answer_question(id: engine.pending_question.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
    end

    it "raises when the selection is not a subset of the options" do
      engine = build_engine
      turn_thread, _box, _events = request_in_background(engine, payload)
      expect { engine.answer_question(id: engine.pending_question.id, selected: ["Birds"]) }
        .to raise_error(ArgumentError, /invalid selection/)
      engine.answer_question(id: engine.pending_question.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
    end

    it "raises when multiple selections are given for a single-select question" do
      engine = build_engine
      turn_thread, _box, _events = request_in_background(engine, payload)
      expect { engine.answer_question(id: engine.pending_question.id, selected: %w[Cats Dogs]) }
        .to raise_error(ArgumentError, /single-select/)
      engine.answer_question(id: engine.pending_question.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
    end

    it "raises when neither selection nor freeform is provided" do
      engine = build_engine
      turn_thread, _box, _events = request_in_background(engine, payload)
      expect { engine.answer_question(id: engine.pending_question.id, selected: [], freeform: nil) }
        .to raise_error(ArgumentError, /selection required/)
      engine.answer_question(id: engine.pending_question.id, selected: ["Cats"])
      join!(turn_thread, "the question's turn")
    end

    it "accepts multiple selections for a multi-select question" do
      engine = build_engine
      turn_thread, result_box, _events = request_in_background(engine, payload.merge(multi_select: true))
      engine.answer_question(id: engine.pending_question.id, selected: %w[Cats Dogs])
      join!(turn_thread, "the question's turn")

      answer = JSON.parse(result_box[:result])
      expect(answer["selected"]).to eq(%w[Cats Dogs])
      expect(answer["selected_indices"]).to eq([0, 1])
    end

    it "accepts freeform-only answers when allow_freeform is set" do
      engine = build_engine
      turn_thread, result_box, _events = request_in_background(engine, payload.merge(allow_freeform: true))
      engine.answer_question(id: engine.pending_question.id, selected: [], freeform: "Something else")
      join!(turn_thread, "the question's turn")

      answer = JSON.parse(result_box[:result])
      expect(answer["selected"]).to eq([])
      expect(answer["freeform"]).to eq("Something else")
    end
  end

  describe "first responder wins (several UIs answering the same question)" do
    it "rejects a second answer that lands before the turn thread clears the question" do
      engine = build_engine
      turn_thread, result_box, _events = request_in_background(engine, payload)
      qid = engine.pending_question.id

      # Hold the question lock across both answers: this is exactly the window
      # between the first answer and the turn thread clearing @pending_question.
      engine.question_desk.instance_variable_get(:@lock).synchronize do
        engine.answer_question(id: qid, selected: ["Cats"])
        expect { engine.answer_question(id: qid, selected: ["Dogs"]) }
          .to raise_error(Samagotchi::Engine::QuestionNotPending, /already answered/)
      end
      join!(turn_thread, "the question's turn")

      expect(JSON.parse(result_box[:result])["selected"]).to eq(["Cats"])
    end

    it "rejects an answer to a cancelled question" do
      engine = build_engine
      turn_thread, _result_box, _events = request_in_background(engine, payload)
      qid = engine.pending_question.id

      engine.question_desk.instance_variable_get(:@lock).synchronize do
        engine.cancel_question("other client")
        expect { engine.answer_question(id: qid, selected: ["Cats"]) }
          .to raise_error(Samagotchi::Engine::QuestionNotPending, /cancelled/)
      end
      join!(turn_thread, "the question's turn")
    end

    it "doesn't cancel a question once an answer is recorded (the answer wins, nothing is announced)" do
      engine = build_engine
      turn_thread, result_box, events = request_in_background(engine, payload)
      qid = engine.pending_question.id

      cancelled = nil
      engine.question_desk.instance_variable_get(:@lock).synchronize do
        engine.answer_question(id: qid, selected: ["Cats"])
        cancelled = engine.cancel_question("dismissed", id: qid)
      end
      join!(turn_thread, "the question's turn")

      expect(cancelled).to be(false)
      expect(JSON.parse(result_box[:result])["selected"]).to eq(["Cats"])
      expect(events.map { |e| e[:type] }).not_to include(:question_cancelled)
    end

    it "cancels only the question it names with id:" do
      engine = build_engine
      turn_thread, result_box, events = request_in_background(engine, payload)
      qid = engine.pending_question.id

      expect(engine.cancel_question("dismissed", id: "an-older-one")).to be(false)
      expect(engine.pending_question.status).to eq("pending")

      expect(engine.cancel_question("dismissed", id: qid)).to be(true)
      join!(turn_thread, "the question's turn")
      expect(JSON.parse(result_box[:result])).to include("dismissed" => true).and(satisfy { |r| !r.key?("error") })
      expect(events.select { |e| e[:type] == :question_cancelled }.map { |e| e[:id] }).to eq([qid])
    end

    it "keeps QuestionNotPending an ArgumentError for existing callers" do
      expect(Samagotchi::Engine::QuestionNotPending.ancestors).to include(ArgumentError)
    end
  end
end

RSpec.describe "Engine ↔ KernelLoop question link" do
  # The Engine's tool host must route ask_user_question into the Engine's
  # blocking request_question.
  it "the kernel's ask_user_question reaches Engine#request_question" do
    engine = Samagotchi::Engine.new(client: double("client"))
    tool_host = engine_tool_host(engine)
    allow(engine).to receive(:request_question).and_return('{"selected":["Cats"]}')

    result = tool_host.dispatch_tool_call(name: "ask_user_question", question: "Pets?", options: %w[Cats Dogs])

    expect(engine).to have_received(:request_question).with(include(question: "Pets?", options: %w[Cats Dogs]))
    expect(result[:output]).to eq(%([ask_user_question]\n{"selected":["Cats"]}))
  end

  # The tool validates; a bad call never opens a question.
  it "answers a bad call with the plain-text validation error, without asking" do
    engine = Samagotchi::Engine.new(client: double("client"))
    tool_host = engine_tool_host(engine)
    allow(engine.question_desk).to receive(:open_question)

    nine = (1..9).map { |n| "Option #{n}" }
    outputs = [
      tool_host.dispatch_tool_call(name: "ask_user_question", question: "<|tool_call|>", options: %w[A B]),
      tool_host.dispatch_tool_call(name: "ask_user_question", question: "Pick", options: []),
      tool_host.dispatch_tool_call(name: "ask_user_question", question: "Pick", options: nine)
    ].map { |r| r[:output] }

    expect(outputs).to eq([
      "[ask_user_question]\nError: ask_user_question requires 'question'",
      "[ask_user_question]\n#{Samagotchi::Tools::AskUserQuestion.options_count_error(0)}",
      "[ask_user_question]\n#{Samagotchi::Tools::AskUserQuestion.options_count_error(9)}"
    ])
    expect(engine.question_desk).not_to have_received(:open_question)
    expect(engine.pending_question).to be_nil
  end
end
