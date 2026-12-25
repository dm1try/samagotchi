# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/test_backend"
require "support/failing_saves"
require "support/worker_loop_rounds"

require "samagotchi/engine"
require "samagotchi/bridge"
require "samagotchi/worker"
require "samagotchi/context_sources"

# A worker turns its attached context's changes into context notes between
# turns (ContextAbsorber), never into a session that has had no turn yet.
RSpec.describe Samagotchi::Worker, "attached context" do
  include WorkerLoopRounds

  around do |example|
    original_model = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    WebMock.allow_net_connect! if defined?(WebMock)
    example.run
  ensure
    WebMock.disable_net_connect! if defined?(WebMock)
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original_model
  end

  let(:tmpdir) { Dir.mktmpdir("worker-context-spec") }
  # Nested: the context root is next to the sessions dir.
  let(:state_dir) { File.join(tmpdir, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:history) { [{ role: "system", content: "sys" }, { role: "user", content: "a" }, { role: "model", content: "b" }] }
  let!(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir).tap do |s|
      s.messages = history
      s.save(state_dir: state_dir)
    end
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  let(:own) { Samagotchi::ContextSources.session_location(session.id, state_dir: state_dir) }
  let!(:engine) { Samagotchi::Engine.new(client: test_client) }
  let(:turns) { Queue.new }
  let(:events) { [] }
  let(:result) { instance_double(Samagotchi::LLM::ModelResult, output: "", canceled?: false, resumable?: false) }

  before do
    FileUtils.mkdir_p(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))
    allow(Samagotchi::Engine).to receive(:new).and_return(engine)
    allow(engine).to receive(:start_idle)
    allow(engine).to receive(:stop_idle)
    allow(engine).to receive(:run_turn) do |turn_session, prompt, **|
      turns << [prompt, turn_session.messages.filter_map { |m| m[:context_source] }]
      result
    end
    engine.subscribe(observer: ->(event) { events << event })
  end

  after do
    @thread&.kill
    join!(@thread, "the worker thread") if @thread
    FileUtils.rm_rf(tmpdir)
  end

  def start_worker(poll_interval: 0.05, idle_exit_minutes: 0)
    worker = described_class.new(session_id: session.id, state_dir: state_dir, session_dir: session_dir,
                                 idle_exit_minutes: idle_exit_minutes, poll_interval: poll_interval)
    count_loop_rounds(worker)
    @thread = Thread.new { worker.run }
    @thread.report_on_exception = false
    wait_for("the worker's sidecar") { File.exist?(File.join(session_dir, Samagotchi::WorkerSidecar::FILE)) }
    worker
  end

  def attach(name, text)
    own.add(Samagotchi::ContextSources::Source.new(name: name, cmd: nil, every_seconds: nil, why: "spec", hint: nil,
                                                   scope: "session", added_by: "cli", created_at: nil))
    push(name, text)
  end

  def push(name, text, wake: false, summary: nil)
    own.record_text(name, Samagotchi::ContextSources::Fetched.new(text: text, summary: summary, wake: wake, hint: nil))
  end

  def saved_context_notes
    Samagotchi::Session.load(session.id, state_dir: state_dir).messages.select { |m| m[:context_source] }
  end

  it "adds an attached note while idle, saved and announced with its source, then an updated one; no turn runs" do
    start_worker

    attach("notes", "first")
    wait_for("the attached note to be saved") { saved_context_notes.size == 1 }
    expect(saved_context_notes.first[:content]).to include("[CONTEXT NOTE from context notes", "Attached: notes. Why: spec.")
    expect(events).to include(include(type: :context_added, context_source: "notes", source: "context notes"))
    wait_for("the note's change to be marked seen") { own.subscription("notes").seen }

    push("notes", "second")
    wait_for("the updated note to be saved") { saved_context_notes.size == 2 }
    expect(saved_context_notes.last[:content]).to include("Updated: notes.")
    loop_rounds
    expect(turns).to be_empty
  end

  it "runs a command source at start, notes its text, and still exits idle on time (polling isn't activity)" do
    own.add(Samagotchi::ContextSources::Source.new(name: "date", cmd: "date +%s%N", every_seconds: 30, why: nil,
                                                   hint: nil, scope: "session", added_by: "cli", created_at: nil))
    start_worker(idle_exit_minutes: 0.01)

    wait_for("the command source's note to be saved") { saved_context_notes.any? }
    expect(saved_context_notes.first[:content]).to include("Attached: date.")
    expect(join!(@thread, "the worker").value).to eq(:idle_exit)
  end

  # chi page expect (Pages::Expect): its note waits for a prompt.
  describe "a held source" do
    before do
      own.expect(Samagotchi::ContextSources::Source.new(name: "page-usage", cmd: nil, every_seconds: nil, why: nil, hint: nil,
                                                        scope: "session", added_by: "agent", created_at: nil),
                 page: "usage", fetched: choice("7 days"))
    end

    def choice(label)
      Samagotchi::ContextSources::Fetched.new(text: "Period: #{label}", summary: "Period: #{label}", wake: false, hint: nil)
    end

    def press(label) = own.record_text("page-usage", choice(label))

    def send_prompt(text, client_id: "web:tab", **)
      Samagotchi::SessionManager.write_turn_input(session.id, client_id: client_id, prompt: text, state_dir: state_dir, **)
    end

    it "gives an idle session no note until the next prompt, whose turn has one with the last choice" do
      start_worker
      press("30 days")
      loop_rounds
      press("14 days")
      loop_rounds
      expect(saved_context_notes).to be_empty

      send_prompt("why is this so high?")
      expect(pop!(turns, "the prompt's turn")).to eq(["why is this so high?", ["page-usage"]])
      expect(saved_context_notes.map { |note| note[:content] }).to match([include("> Period: 14 days\n")])

      send_prompt("and now?")
      expect(pop!(turns, "the next turn")).to eq(["and now?", ["page-usage"]])
    end

    it "waits through turns the owner didn't write: a participant's, a schedule's, a parent's, an agent's" do
      allow_any_instance_of(Samagotchi::WorkerParticipantGate).to receive(:refusal).and_return(nil)
      attach("ci", "red")
      start_worker
      press("30 days")
      send_prompt("theirs", client_id: "participant:p1", author: "p:p1")
      expect(pop!(turns, "the participant's turn")).to eq(["theirs", ["ci"]])
      %w[system:schedule:s1 delegate:12345678 child:12345678 agent:claude].each do |sender|
        send_prompt(sender, client_id: sender)
        expect(pop!(turns, "the turn of #{sender}")).to eq([sender, ["ci"]])
      end

      send_prompt("mine")
      expect(pop!(turns, "the owner's turn")).to eq(["mine", %w[ci page-usage]])
    end

    it "keeps a press through a worker's exit, with no note as it leaves" do
      press("30 days")
      start_worker(idle_exit_minutes: 0.01)
      expect(join!(@thread, "the worker").value).to eq(:idle_exit)
      expect(saved_context_notes).to be_empty

      send_prompt("why is this so high?")
      start_worker
      expect(pop!(turns, "the prompt's turn")).to eq(["why is this so high?", ["page-usage"]])
    end

    it "leaves a press during a running turn for the next one" do
      release = Queue.new
      allow(engine).to receive(:run_turn) do |turn_session, prompt, **|
        turns << [prompt, turn_session.messages.filter_map { |m| m[:context_source] }]
        release.pop if prompt == "one"
        result
      end
      start_worker
      send_prompt("one")
      expect(pop!(turns, "the first turn")).to eq(["one", []])
      press("30 days")
      release << true
      loop_rounds
      expect(saved_context_notes).to be_empty

      send_prompt("two")
      expect(pop!(turns, "the second turn")).to eq(["two", ["page-usage"]])
    end
  end

  context "in a session with no turn yet" do
    let(:history) { [] }

    it "waits for the first prompt, and its turn sees the note" do
      start_worker
      attach("notes", "early")
      loop_rounds
      expect(saved_context_notes).to be_empty

      Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "hello", state_dir: state_dir)

      expect(pop!(turns, "the first prompt's turn")).to eq(["hello", ["notes"]])
    end

    it "still lets the session count as empty" do
      start_worker
      attach("notes", "early")
      loop_rounds

      expect(Samagotchi::SessionManager.empty_session?(session.id, state_dir: state_dir, default_model: "Gemma-4B-it"))
        .to be(true)
    end
  end

  describe "a candidate the prompt mentions (ContextCandidates)" do
    def propose(name, cmd, mentions)
      own.add_candidate(Samagotchi::ContextSources::Candidate.new(name: name, url: nil, cmd: cmd, title: "the #{name}",
                                                                  describe: nil, mentions: mentions,
                                                                  proposed_by: "plugin:spec", at: nil))
    end

    it "attaches it and fetches it first, so its note, naming the mention, reaches that same turn" do
      propose("ci-x", "sleep 0.3; printf 'ci is green'", ["feat/foo-bar"])
      start_worker

      Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "look at feat/foo-bar please", state_dir: state_dir)

      expect(pop!(turns, "the mentioning turn")).to eq(["look at feat/foo-bar please", ["ci-x"]])
      expect(own.source("ci-x")).to have_attributes(why: "you mentioned feat/foo-bar", title: "the ci-x", added_by: "plugin:spec")
      expect(saved_context_notes.last[:content]).to include("Attached: ci-x. Why: you mentioned feat/foo-bar.")
    end

    it "attaches nothing for a prompt that doesn't mention it" do
      propose("ci-x", "printf 'ci is green'", ["feat/foo-bar"])
      start_worker

      Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "something else", state_dir: state_dir)
      expect(pop!(turns, "the first turn")).to eq(["something else", []])
      expect(own.source("ci-x")).to be_nil
    end
  end

  it "doesn't preview a session by an attached context note" do
    start_worker
    attach("notes", "first")
    wait_for("the attached note to be saved") { saved_context_notes.any? }

    reloaded = Samagotchi::Session.load(session.id, state_dir: state_dir)
    reloaded.messages = reloaded.messages.reject { |m| %w[user model].include?(m[:role].to_s) }
    reloaded.first_preview = nil
    reloaded.compute_first_preview!
    expect(reloaded.first_preview).to be_nil
  end

  describe "a change that asks to wake (C4)" do
    let(:config) { { "session.max_wakes" => 10, "context.wake" => true } }
    let(:wake_turns) { Queue.new }

    before do
      stub_const("Samagotchi::Worker::WAKE_START_GRACE", 0)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      config.each_key { |key| allow(Samagotchi::Config).to receive(:get).with(key) { config[key] } }
      allow(engine).to receive(:run_turn) do |turn_session, prompt, **kwargs|
        wake_turns << [prompt, kwargs, turn_session.messages.last]
        if @fail_next
          error = Samagotchi::LLM::ServerError.new("main: HTTP 500: boom", host: "main", status: 500)
          # :kept: the turn got to tool steps (Engine#failed_messages marks it).
          error = Samagotchi::LLM::FailedTurn.attach(error, nil).tap { |e| e.kept_steps = 2 } if @fail_next == :kept
          @fail_next = false
          raise error
        end
        result
      end
    end

    # Attached and noted, so the next text is an update.
    def attach_seen(name)
      attach(name, "v1")
      wait_for("the attached change to be marked seen") { own.subscription(name).seen }
    end

    it "starts a continue turn from context:<name> whose first message is the wake note, marked as the turn's start" do
      start_worker
      attach_seen("pr-7")

      push("pr-7", "v2", wake: true, summary: "review: changes requested by @bob")

      prompt, kwargs, last = pop!(wake_turns, "the wake turn")
      expect(prompt).to be_nil
      expect(kwargs).to include(continue: true, origin: have_attributes(client_id: "context:pr-7", enqueued_id: /\Awake-\h{16}\z/))
      expect(last).to include(role: "system", kind: "note", context_source: "pr-7", turn_start: true, turn_id: kwargs[:id])
      expect(last[:content]).to include("> review: changes requested by @bob\nchi started this turn because the source changed")
      expect(own.subscription("pr-7").wakes_at).to be_truthy
      expect(saved_context_notes.last).to include(turn_start: true, turn_id: kwargs[:id])
    end

    it "wakes for a session push source added empty whose first push asks: the turn opens with the attached note" do
      own.add(Samagotchi::ContextSources::Source.new(name: "claude-outbox", cmd: nil, every_seconds: nil, why: nil,
                                                     hint: nil, scope: "session", added_by: "cli", created_at: nil))
      start_worker

      push("claude-outbox", "looks good", wake: true)

      prompt, kwargs, last = pop!(wake_turns, "the wake turn")
      expect(prompt).to be_nil
      expect(kwargs).to include(continue: true, origin: have_attributes(client_id: "context:claude-outbox", enqueued_id: /\Awake-\h{16}\z/))
      expect(last).to include(role: "system", kind: "note", context_source: "claude-outbox", turn_start: true)
      expect(last[:content]).to include("\nAttached: claude-outbox.\n")
        .and end_with("\n#{Samagotchi::ContextAbsorber::WAKE_LAST_LINE}\n[END NOTE]")
      expect(own.subscription("claude-outbox").wakes_at).to be_truthy
    end

    it "keeps a pushed wake unseen during start grace and wakes it after grace" do
      grace_left = 30 # the example ends the grace itself: a real one can run out first on a loaded runner
      allow_any_instance_of(Samagotchi::WorkerWakes).to receive(:grace_left) { grace_left }
      start_worker(poll_interval: 0.01)
      own.add(Samagotchi::ContextSources::Source.new(name: "claude-outbox", cmd: nil, every_seconds: nil, why: nil,
                                                     hint: nil, scope: "session", added_by: "cli", created_at: nil))
      push("claude-outbox", "looks good", wake: true)
      loop_rounds

      expect(saved_context_notes).to be_empty
      expect(own.subscription("claude-outbox").seen).to be_nil

      grace_left = 0
      prompt, kwargs, = pop!(wake_turns, "the wake after start grace")
      expect(prompt).to be_nil
      expect(kwargs[:origin]).to have_attributes(client_id: "context:claude-outbox")
      expect(own.subscription("claude-outbox").seen).to eq(Samagotchi::ContextSources.revision_of("looks good"))
    end

    it "wakes once per source in 10 minutes: a second change arrives as a plain note" do
      start_worker
      attach_seen("pr-7")
      push("pr-7", "v2", wake: true)
      pop!(wake_turns, "the wake turn")

      push("pr-7", "v3", wake: true)
      wait_for("the second change's plain note") { saved_context_notes.size == 3 }
      expect(saved_context_notes.last[:content]).to include("don't act on it unless your user asks you to")
      expect(saved_context_notes.last).not_to have_key(:turn_start)
      loop_rounds
      expect(wake_turns).to be_empty
    end

    it "doesn't wake with context.wake false" do
      config["context.wake"] = false
      start_worker
      attach_seen("pr-7")
      push("pr-7", "v2", wake: true)

      wait_for("the change's note") { saved_context_notes.size == 2 }
      loop_rounds
      expect(wake_turns).to be_empty
    end

    it "shares session.max_wakes with delegate reports: past it changes are plain notes" do
      config["session.max_wakes"] = 1
      start_worker
      attach_seen("a")
      attach_seen("b")
      push("a", "v2", wake: true)
      pop!(wake_turns, "the wake turn")

      push("b", "v2", wake: true)
      wait_for("b's change as a plain note") { saved_context_notes.count { |m| m[:context_source] == "b" } == 2 }
      loop_rounds
      expect(wake_turns).to be_empty
    end

    # Review item 3 (part 2): an exit or restart asked for doesn't wait
    # out a wake turn. Both land while the loop is in its wait, on its own
    # thread: a pass still in flight here could take the change before the
    # request comes.
    it "doesn't wake for a change that comes with an exit request: the worker leaves, the change a note" do
      worker = start_worker(poll_interval: 30)
      waker = worker.instance_variable_get(:@waker)
      attach("pr-7", "v1")
      waker.wake
      wait_for("the attached change to be marked seen") { own.subscription("pr-7").seen }

      refusals = []
      allow(waker).to receive(:wait).and_wrap_original do |original, *args|
        if refusals.empty?
          push("pr-7", "v2", wake: true)
          refusals << worker.send(:exit_request, "web:tab")
        end
        original.call(*args)
      end
      waker.wake

      expect(join!(@thread, "the worker").value).to eq(:exit_requested)
      expect(refusals).to eq([nil])
      expect(wake_turns).to be_empty
      expect(saved_context_notes.last[:content]).to include("Updated: pr-7.")
    end

    # The request need not wait for the loop to come round: it can land in a
    # pass already in flight, after its look at the context and before the
    # leave check. Nothing later can pick the change up (the poller stops with
    # the worker), so the leave itself notes it, as it does for a task that
    # finished in the same gap.
    it "notes a change that arrives after the leaving pass looked at the context" do
      worker = start_worker(poll_interval: 30)
      attach("pr-7", "v1")
      worker.instance_variable_get(:@waker).wake
      wait_for("the attached change to be marked seen") { own.subscription("pr-7").seen }
      loop_rounds

      # idle_pass's idle-exit check is the point of a pass that has already
      # absorbed: land the change and the request there, so no later pass sees
      # them.
      allow_any_instance_of(Samagotchi::WorkerIdleExit).to receive(:due?).and_wrap_original do |original|
        push("pr-7", "v2", wake: true)
        worker.send(:exit_request, "web:tab")
        original.call
      end
      worker.instance_variable_get(:@waker).wake

      expect(join!(@thread, "the worker").value).to eq(:exit_requested)
      expect(wake_turns).to be_empty
      expect(saved_context_notes.last[:content]).to include("Updated: pr-7.")
    end

    it "pauses wakes after a failed wake turn, keeping its note as a plain one (a reload draws no empty turn)" do
      start_worker
      attach_seen("a")
      attach_seen("b")
      @fail_next = true
      push("a", "v2", wake: true)
      pop!(wake_turns, "the wake turn")
      wait_for("the failed wake turn's turn note") { Samagotchi::Session.load(session.id, state_dir: state_dir).messages.last[:kind] == "turn_note" }
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).messages.last[:content])
        .to include("The wake turn for the change in attached context a was not answered")
      note = saved_context_notes.last
      expect(note).to include(context_source: "a")
      expect(note).not_to include(:turn_start, :turn_id)
      expect(note[:content]).to include("don't act on it unless your user asks you to")

      push("b", "v2", wake: true)
      wait_for("b's change as a plain note") { saved_context_notes.count { |m| m[:context_source] == "b" } == 2 }
      loop_rounds
      expect(wake_turns).to be_empty
    end

    # A Stop (or a before_turn hook's cancel) before the model call restores
    # the conversation to before the turn: the wake note stays, as a plain
    # one, and wakes pause as after a failure (the delegate and task wakes' rule).
    it "unmarks a wake turn stopped before the model call and pauses wakes until a human's input" do
      stopped = instance_double(Samagotchi::LLM::ModelResult, output: "", canceled?: true, resumable?: false,
                                                              conversation: nil)
      allow(engine).to receive(:run_turn) do |turn_session, prompt, **kwargs|
        wake_turns << [prompt, kwargs, turn_session.messages.last]
        @stopped_once ? result : (@stopped_once = true) && stopped
      end
      start_worker
      attach_seen("a")
      attach_seen("b")
      push("a", "v2", wake: true)
      pop!(wake_turns, "the wake turn")
      wait_for("the stopped wake turn's note, unmarked") { saved_context_notes.last.then { |m| m[:context_source] == "a" && !m.key?(:turn_start) } }
      expect(saved_context_notes.last).not_to include(:turn_id)

      push("b", "v2", wake: true)
      wait_for("b's change as a plain note") { saved_context_notes.count { |m| m[:context_source] == "b" } == 2 }
      expect(saved_context_notes.last).not_to include(:turn_start)
      loop_rounds
      expect(wake_turns).to be_empty
    end

    it "keeps a failed wake turn that got to tool steps, its wake mark too, and still pauses wakes" do
      start_worker
      attach_seen("a")
      attach_seen("b")
      @fail_next = :kept
      push("a", "v2", wake: true)
      pop!(wake_turns, "the wake turn")
      wait_for("the failed wake turn's turn note") { Samagotchi::Session.load(session.id, state_dir: state_dir).messages.last[:kind] == "turn_note" }
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).messages.last[:content])
        .to include("failed after 2 tool steps").and include("the wake turn for the change in attached context a stopped there")
      expect(saved_context_notes.last).to include(context_source: "a", turn_start: true)

      push("b", "v2", wake: true)
      wait_for("b's change as a plain note") { saved_context_notes.count { |m| m[:context_source] == "b" } == 2 }
      loop_rounds
      expect(wake_turns).to be_empty
    end
  end

  describe "a failing save" do
    include_context "failing session saves"

    it "doesn't mark the change seen until a save holds the note" do
      start_worker
      saves_fail!

      attach("notes", "first")
      wait_for("the context save to fail") { failed_saves.include?(:context) }
      expect(own.subscription("notes").seen).to be_nil

      saves_fail!(false)
      wait_for("the change to be marked seen once a save holds") { own.subscription("notes").seen }
      expect(saved_context_notes.size).to eq(1)
    end
  end
end
