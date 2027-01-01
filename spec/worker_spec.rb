# frozen_string_literal: true

require "spec_helper"
require "support/worker_fixtures"
require "samagotchi/worker_link"
require "tmpdir"
require "net/http"
require "json"
require "support/test_backend"
require "support/failing_saves"
require "support/worker_loop_rounds"
require "support/bridge_auth"

require "samagotchi/engine"
require "samagotchi/bridge"
require "samagotchi/bridge_client"
require "samagotchi/worker"
require "support/participants_bundle"
require "support/edit_cases"
require "support/task_dirs"

RSpec.describe Samagotchi::Worker do
  include BridgeAuth

  include WorkerLoopRounds
  include WorkerFixtures

  def cmd(**fields) = Samagotchi::QueuedCommand.new(**fields)

  describe "#activity_snapshot" do
    it "reports the worker's running, queued, open-stream and idle-hold signals" do
      Dir.mktmpdir("worker-activity-snapshot") do |dir|
        worker = described_class.new(session_id: "session", state_dir: dir, session_dir: dir)
        worker.instance_variable_get(:@command_queue) << :queued
        worker.instance_variable_set(:@engine, double(reminder_store: double(any?: true)))
        worker.instance_variable_set(:@turn_state, instance_double(Samagotchi::TurnState, running?: true))
        worker.instance_variable_set(:@turn_flow, double(awaiting_continue?: true))
        worker.instance_variable_set(:@bridge, double(open_streams: 2))
        worker.instance_variable_set(:@task_wakes, double(watch: double(holding: %i[one two])))

        expect(worker.send(:activity_snapshot)).to eq(
          turn_running: true,
          input_pending: true,
          awaiting_continue: true,
          open_streams: 2,
          reminders: 1,
          tasks_holding: 2
        )
      end
    end
  end

  describe "#prune_tombstones" do
    it "drops a week-old record of a message a turn forwarded, with the other per-input records" do
      Dir.mktmpdir("worker-prune") do |dir|
        Samagotchi::ForwardedTurn.record(dir, "t1", to: SecureRandom.uuid, to_turn: "s1")
        old = Time.now - Samagotchi::SessionInbox::TOMBSTONE_MAX_AGE - 60
        File.utime(old, old, File.join(dir, "input", "forwarded", "t1"))
        described_class.new(session_id: "session", state_dir: dir, session_dir: dir).send(:prune_tombstones)
        expect(Samagotchi::ForwardedTurn.entries(dir, "t1")).to eq([])
      end
    end
  end

  describe "#teardown thread diagnostics" do
    # log_left lists every marked thread of the process; another example's
    # leftover (a bridge-accept loop still ending) is not this teardown's.
    # Only the threads started in the example are listed.
    before do
      earlier = Samagotchi::BackgroundThread.list
      allow(Samagotchi::BackgroundThread).to receive(:list).and_wrap_original do |original, **options|
        original.call(**options) - earlier
      end
    end

    # The lock stays held through the teardown's waits, as written down
    # here by hand: a wait that grows (or a new one) fails this until the
    # budget and this list are looked at again.
    it "budgets the lock's leave for the teardown's waits" do
      waits = [
        [Samagotchi::IdleScheduler::STOP_JOIN_SECONDS, 1.0], [Samagotchi::PromptWarmup::STOP_JOIN_SECONDS, 1.0],
        [Samagotchi::Engine::SHUTDOWN_JOIN_SECONDS, 3.0], [Samagotchi::Tools::TaskRuntime::SETTLE_ON_EXIT_SECONDS, 4.0],
        [Samagotchi::Engine::SIDE_JUDGMENTS_JOIN_SECONDS, 1.0], [Samagotchi::Bridge::REQUEST_GRACE_SECONDS, 1.0],
        [Samagotchi::Bridge::RELAY_WATCHER_JOIN_SECONDS, 1.0], [Samagotchi::Bridge::Audience::JOIN_SECONDS, 1.0],
        [Samagotchi::Bridge::ACCEPT_JOIN_SECONDS, 2.0], [Samagotchi::ChildRing::WAKE_JOIN_SECONDS, 5.0]
      ]
      expect(waits.map(&:first)).to eq(waits.map(&:last))
      # The join and the settle share one deadline (the longer); 3 s of slack
      # for the joins with no bound of their own.
      expect(described_class.teardown_leave_wait).to eq(1.0 + 1.0 + 4.0 + 1.0 + 1.0 + 1.0 + 1.0 + 2.0 + 5.0 + 3.0)
    end

    def teardown_worker
      worker = described_class.allocate
      worker.instance_variable_set(:@event_log, Samagotchi::SessionObserver.new)
      worker.instance_variable_set(:@context_poller, double(stop: nil))
      worker.instance_variable_set(:@engine, double(shutdown: nil))
      worker.instance_variable_set(:@bridge, double(stop: nil, close_intake: nil))
      allow(worker).to receive(:drop_queued_commands)
      allow(worker).to receive(:mark_leaving)
      allow(Samagotchi::ChildRing).to receive(:await_wakes)
      worker
    end

    # The intake closes, the lock marked leaving first, with the event log
    # held, before the Engine's shutdown: no request starts a thread its
    # join misses, and a client finding the port shut reads Leaving.
    it "marks leaving and closes the intake under the event log before the Engine's shutdown, the Bridge last" do
      worker = teardown_worker
      event_log = worker.instance_variable_get(:@event_log)
      engine = worker.instance_variable_get(:@engine)
      bridge = worker.instance_variable_get(:@bridge)
      held = []
      expect(worker).to(receive(:mark_leaving).with(wait: described_class.teardown_leave_wait).ordered { held << event_log.held? })
      expect(bridge).to(receive(:close_intake).ordered { held << event_log.held? })
      expect(worker).to receive(:drop_queued_commands).ordered
      expect(engine).to receive(:shutdown).ordered
      expect(bridge).to receive(:stop).ordered
      expect(Samagotchi::ChildRing).to receive(:await_wakes).ordered

      worker.send(:teardown)

      expect(held).to eq([true, true])
    end

    it "still shuts the Engine down and stops the Bridge when closing the intake raises" do
      worker = teardown_worker
      bridge = worker.instance_variable_get(:@bridge)
      allow(bridge).to receive(:close_intake).and_raise(IOError, "closed")
      expect(Samagotchi::Log).to receive(:warn).with(:worker, "close_intake_failed", error: "IOError", msg: "closed")

      worker.send(:teardown)

      expect(worker.instance_variable_get(:@engine)).to have_received(:shutdown)
      expect(bridge).to have_received(:stop)
    end

    it "logs remaining marked threads once after the bridge and child wakes stop" do
      gate = Queue.new
      leaked = Samagotchi::BackgroundThread.start("leaked-loop", area: :worker, kind: :loop) { gate.pop }
      signal = Samagotchi::BackgroundThread.start("signal:TERM", area: :worker, kind: :one_shot) { gate.pop }
      wait_for("the teardown threads to start") { leaked.status == "sleep" && signal.status == "sleep" }

      expect(Samagotchi::ChildRing).to receive(:await_wakes).ordered
      expect(Samagotchi::Log).to receive(:info).with(
        :worker, "threads_left", names: ["leaked-loop"], kinds: ["loop"]
      ).ordered

      teardown_worker.send(:teardown)
    ensure
      [leaked, signal].compact.each { |thread| thread.kill; thread.join }
    end

    it "writes no thread diagnostic when no marked thread remains" do
      expect(Samagotchi::Log).not_to receive(:info).with(:worker, "threads_left", anything)

      teardown_worker.send(:teardown)
    end
  end

  describe Samagotchi::Worker::Waker do
    let(:waker) { described_class.new }

    it "returns at once when woken, and false after the timeout when not" do
      waker.wake
      expect(waker.wait(5)).to be(true)

      started = mono
      expect(waker.wait(0.05)).to be(false)
      expect(mono - started).to be >= 0.05
    end

    it "drains every wake at once, so the loop doesn't spin" do
      3.times { waker.wake }
      expect(waker.wait(1)).to be(true)
      expect(waker.wait(0.05)).to be(false)
    end

    it "keeps a wake that comes after the drain" do
      waker.wake
      waker.wait(1)
      waker.wake
      expect(waker.wait(0.05)).to be(true)
    end

    it "wakes a waiting thread" do
      # true means woken, not timed out; the bound sits well under the 10 s
      # timeout so a loaded CI runner doesn't flake it.
      woken = Thread.new { waker.wait(10) }
      # Asleep in the wait, not about to enter it.
      wait_for("the thread to sleep in the wait") { woken.status == "sleep" }
      started = mono
      waker.wake
      expect(woken.value).to be(true)
      expect(mono - started).to be < time_bound(5, below: 10)
    end
  end

  describe "#run" do
    around do |example|
      original_model = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
      WebMock.allow_net_connect! if defined?(WebMock)
      example.run
    ensure
      WebMock.disable_net_connect! if defined?(WebMock)
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original_model
    end

    let(:tmpdir) { Dir.mktmpdir("worker-spec") }
    let!(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir).tap do |s|
        s.save(state_dir: tmpdir)
      end
    end
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }
    let!(:engine) do
      Samagotchi::Engine.new(client: test_client)
    end
    let(:turns) { Queue.new }
    let(:result) { instance_double(Samagotchi::LLM::ModelResult, output: "", canceled?: false, resumable?: false) }

    before do
      FileUtils.mkdir_p(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))
      allow(Samagotchi::Engine).to receive(:new) do |**kwargs|
        @reminder_callback = kwargs.dig(:reminders, :callback)
        engine
      end
      allow(engine).to receive(:start_idle)
      allow(engine).to receive(:stop_idle)
      allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
        turns << [prompt, mono, kwargs]
        result
      end
    end

    after do
      @thread&.kill
      join!(@thread, "the worker thread") if @thread
      FileUtils.rm_rf(tmpdir)
    end

    # Runs the worker on a thread; what #run returns is the thread's value.
    def start_worker(poll_interval: 5, idle_exit_minutes: 0, **signal_args)
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: idle_exit_minutes, poll_interval: poll_interval, **signal_args)
      @worker = worker
      hold_worker(session_dir) if worker_locks.empty?
      count_loop_rounds(worker)
      @thread = Thread.new { worker.run }
      @thread.report_on_exception = false
      # Or its end: a worker that leaves at once (a scratch one whose join
      # grace ran out while it started) writes its sidecar and removes it
      # again faster than a poll here can see.
      wait_for("the worker's sidecar (or its end)") { File.exist?(sidecar) || !@thread.alive? }
      # Let the loop reach its wait (or end): at most what a turn the
      # example holds open would let it.
      wait_until(timeout: 0.5) { !@thread.alive? || loop_waiting?(@thread) } # wait-ok: at most what a turn held open lets it
    end

    # What the worker's thread died of (RSpec's raise_error never rescues
    # a SignalException).
    # The after hook's join would raise it again: the thread is done with.
    def death_of(thread)
      join!(thread, "the worker")
      nil
    rescue SignalException => e
      @thread = nil
      e
    end

    # Whether the worker's loop sleeps on its Waker (nothing to do).
    def loop_waiting?(thread) = thread.backtrace.to_a.any? { |frame| frame.include?("Waker#wait") }

    def sidecar
      File.join(session_dir, Samagotchi::WorkerSidecar::FILE)
    end

    def post_turn(prompt)
      port = JSON.parse(File.read(sidecar))["port"]
      Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                     JSON.generate(session_id: session.id, prompt: prompt),
                     "Content-Type" => "application/json", **bridge_auth(sidecar))
    end

    def next_turn(timeout: 5)
      pop!(turns, "the next turn", timeout: timeout)
    end

    it "announces changed worker-start settings, but not live settings or a return to the startup value" do
      previous_config_home = ENV["XDG_CONFIG_HOME"]
      config_home = File.join(tmpdir, "config")
      config_dir = File.join(config_home, "samagotchi")
      FileUtils.mkdir_p(config_dir)
      config_path = File.join(config_dir, "config.yml")
      ENV["XDG_CONFIG_HOME"] = config_home
      File.write(config_path, "server:\n  port: 8080\nturn:\n  max_iterations: 10\n")
      Samagotchi::ConfigFile.clear_yaml_cache!
      events = []
      engine.subscribe(observer: ->(event) { events << event })

      start_worker
      File.write(config_path, "server:\n  port: 8081\nturn:\n  max_iterations: 20\n")
      File.utime(Time.now + 5, Time.now + 5, config_path)
      Samagotchi::Config.get("server.port")
      wait_for("the config change notice") { events.any? { |event| event[:hook] == "config" } }
      expect(events.select { |event| event[:hook] == "config" }.map { |event| event[:text] })
        .to eq(["server.port changed — applies after a worker restart"])

      File.write(config_path, "server:\n  port: 8080\nturn:\n  max_iterations: 20\n")
      File.utime(Time.now + 10, Time.now + 10, config_path)
      Samagotchi::Config.get("server.port")
      expect(events.select { |event| event[:hook] == "config" }.map { |event| event[:text] })
        .to eq(["server.port changed — applies after a worker restart"])
    ensure
      ENV["XDG_CONFIG_HOME"] = previous_config_home
      Samagotchi::ConfigFile.clear_yaml_cache!
    end

    it "builds its Engine from the session's preloaded and muted memory lists" do
      session.preloaded_memory_names = ["cli_usage"]
      session.muted_memory_names = ["gh-helper"]
      session.save(state_dir: tmpdir)
      kwargs = nil
      allow(Samagotchi::Engine).to receive(:new) do |**given|
        kwargs = given
        engine
      end
      start_worker
      expect(kwargs).to include(memories: ["cli_usage"], muted_memories: ["gh-helper"])
    end

    it "builds its Engine with the session's appended prompt files" do
      session.appended_prompt_files = ["/r/extra.md"]
      session.save(state_dir: tmpdir)
      kwargs = nil
      allow(Samagotchi::Engine).to receive(:new) do |**given|
        kwargs = given
        engine
      end
      start_worker
      expect(kwargs).to include(appended_prompt_files: ["/r/extra.md"])
    end

    it "drops a question a dead worker saved (its turn is gone) and saves, before its Engine sees the session" do
      session.pending_question = { id: "q1", question: "Which?", options: %w[a b] }
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)

      start_worker

      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).pending_question).to be_nil
      expect(engine.session.pending_question).to be_nil
      expect(engine.pending_question).to be_nil
    end

    it "settles a turn an earlier worker died in (interrupted_turn): its note, idle, canceled, saved before the Bridge serves" do
      session.messages = [{ role: "user", content: "task" }, { role: "tool_response", content: "[execute]\nstep1" }]
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.interrupted_turn = { "id" => "t1", "started_at" => "2026-10-12T10:00:00.000Z", "at" => "2026-10-12T10:00:20.000Z",
                                   "iteration" => 2 }
      session.save(state_dir: tmpdir)

      start_worker

      saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      expect(saved.messages.map { |m| m[:content] }.first(2)).to eq(["task", "[execute]\nstep1"])
      expect(saved.messages.last[:content]).to include("cancelled (worker-stopped) after 20s")
      expect(saved).to have_attributes(status: "idle", interrupted_turn: nil)
      expect(saved.last_turn).to be_nil
      expect(engine.session.messages.last[:content]).to include("worker-stopped")
    end

    it "records a settled queued turn's end under its id in the session dir, for that turn's wait" do
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.interrupted_turn = { "id" => "t1", "started_at" => "2026-10-12T10:00:00.000Z", "iteration" => 1, "enqueued_id" => "q1" }
      session.save(state_dir: tmpdir)

      allow(Samagotchi::Log).to receive(:info)
      start_worker

      expect(Samagotchi::Log).to have_received(:info).with(:worker, "interrupted_turn_settled", hash_including(turn_id: "t1", enqueued_id: "q1"))
      dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)
      expect(Samagotchi::TurnCheckpoint.settled_turn(dir, "q1")).to have_attributes(outcome: "canceled", cancel_reason: "worker_stopped")
    end

    # Session.mark_error keeps the crash's reason in last_prompt.
    it "never runs a crash's error text as the first prompt (a worker that crashed before the first turn was saved)" do
      session.messages = []
      session.last_prompt = "first"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      Samagotchi::Session.mark_error(session.id, reason: "undefined method 'x' for nil", state_dir: tmpdir)

      start_worker(poll_interval: 0.02)
      loop_rounds

      expect(turns).to be_empty
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir)).to have_attributes(status: "idle", last_prompt: "")
    end

    it "never leaves a refused first prompt for a later worker to run (an agent's, with no wakes left)" do
      allow_any_instance_of(Samagotchi::WorkerWakes).to receive(:spent?).and_return(true)
      session.messages = []
      session.last_prompt = "from codex"
      session.first_turn_client_id = "agent:codex"
      session.first_turn_id = "f1"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)

      start_worker(poll_interval: 0.02)

      wait_for("the first prompt to go") { Samagotchi::Session.load(session.id, state_dir: tmpdir).last_prompt == "" }
      expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, "f1")).to have_attributes(cancel_reason: "max_wakes")
      expect(turns).to be_empty
    end

    # Refused, then its worker crashed before the prompt left the file: it
    # is queued again, and dropped by the refusal's record.
    it "never runs a refused first prompt whose worker crashed right after the refusal" do
      allow_any_instance_of(Samagotchi::WorkerWakes).to receive(:spent?).and_return(true)
      session.messages = []
      session.last_prompt = "from codex"
      session.first_turn_client_id = "agent:codex"
      session.first_turn_id = "f1"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      crashes = [1]
      allow_any_instance_of(Samagotchi::WorkerInbound).to receive(:forget_initial_prompt).and_wrap_original do |original|
        raise "boom" if crashes.pop

        original.call
      end

      start_worker(poll_interval: 0.02)
      expect(join!(@thread, "the worker").value).to eq(:crashed)
      waiting = Samagotchi::SessionInbox.find_new_input_files(session_dir)
      expect(waiting.size).to eq(1)

      allow_any_instance_of(Samagotchi::WorkerWakes).to receive(:spent?).and_return(false)
      start_worker(poll_interval: 0.02)
      wait_for("the refused prompt to go") { Samagotchi::SessionInbox.find_new_input_files(session_dir).empty? }
      loop_rounds
      expect(turns).to be_empty
    end

    it "prunes week-old removed and settled tombstones as it starts, keeping newer ones" do
      dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)
      old_time = Time.now - Samagotchi::SessionInbox::TOMBSTONE_MAX_AGE - 60
      paths = { old: %w[removed/r-old settled/s-old], new: %w[removed/r-new settled/s-new] }.transform_values do |names|
        names.map do |name|
          path = File.join(dir, Samagotchi::SessionInbox::INPUT_DIR, name)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, "")
          path
        end
      end
      paths[:old].each { |path| File.utime(old_time, old_time, path) }

      start_worker

      expect(paths[:old].map { |path| File.exist?(path) }).to eq([false, false])
      expect(paths[:new].map { |path| File.exist?(path) }).to eq([true, true])
    end

    it "tells its Engine it is a worker, so approvals wait for an attached UI" do
      start_worker
      expect(engine.interface).to eq(:worker)
      ctx = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: engine.send(:plugin_host))
      expect(ctx.frontend).to eq(:worker)
    end

    # The fallback tick is a minute away, so a turn that starts within a few
    # seconds was woken, not ticked; a tight wall-clock bound flaked on a
    # loaded CI runner (0.43 s on Ruby 4.0).
    it "starts a turn posted to its Bridge at once, not on the next tick" do
      start_worker(poll_interval: 60)

      posted_at = mono
      expect(post_turn("PING").code).to eq("202")

      prompt, started_at = next_turn
      expect(prompt).to eq("PING")
      expect(started_at - posted_at).to be < time_bound(5, below: 60)
    end

    it "picks up an input file written without a wake on the fallback tick" do
      start_worker(poll_interval: 0.02)

      Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "from another process", state_dir: tmpdir)

      expect(next_turn&.first).to eq("from another process")
    end

    it "runs a due reminder at once, as a continue turn with no user message" do
      allow(engine).to receive(:reminders_due?).and_return(true)
      start_worker(poll_interval: 60)

      called_at = mono
      @reminder_callback.call(["stretch"])

      prompt, started_at, kwargs = next_turn
      expect(prompt).to be_nil
      expect(kwargs).to include(continue: true)
      # Its own id, minted as it runs; the constant keeps none.
      expect(kwargs[:origin]).to have_attributes(client_id: "system:reminder", enqueued_id: /\Awake-\h{16}\z/)
      expect(described_class::REMINDER_ORIGIN.enqueued_id).to be_nil
      expect(started_at - called_at).to be < time_bound(5, below: 60)
      expect(Dir.children(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))).to be_empty
      expect(engine.due_reminder_names).to be_empty
    end

    it "runs no reminder turn when a prompt's turn already took the due reminders (a stale latch)" do
      allow(engine).to receive(:reminders_due?).and_return(false)
      start_worker(poll_interval: 5)

      @reminder_callback.call(["stretch"])

      loop_rounds
      expect(turns).to be_empty
      expect(engine.due_reminder_names).to be_empty
    end

    # Disk full or a permission error on a save between turns: what it
    # saves is in memory (the next save writes it), so the worker goes on.
    describe "a failing save (Worker#save_or_log)" do
      include_context "failing session saves"

      it "keeps running when the post-turn save fails, and runs the next queued prompt" do
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          turns << [prompt, mono, kwargs]
          saves_fail!
          result
        end
        start_worker(poll_interval: 5)

        post_turn("one")
        expect(next_turn&.first).to eq("one")

        wait_for("the post-turn save to fail") { !failed_saves.empty? }
        expect(failed_saves).to eq([:turn])
        expect(@thread).to be_alive

        saves_fail!(false)
        post_turn("two")
        expect(next_turn&.first).to eq("two")
        expect(@thread).to be_alive
      end

      it "keeps the file of a message it shows until the session with it is saved" do
        old = Samagotchi::SessionInbox.write_input(session_dir, prompt: "too old to run", client_id: "cli:send", enqueued_id: "m1")
        File.utime(Time.now - (2 * 86_400), Time.now - (2 * 86_400), Samagotchi::SessionInbox.claim_input_file(old))
        saves_fail!

        start_worker(poll_interval: 5)

        expect(failed_saves).to eq(%i[interrupted_turn worker_start])
        expect(engine.session.messages.map { |m| m[:content] }).to include("too old to run")
        expect(Samagotchi::SessionInbox.claimed_input?(session_dir, "m1")).to be(true)
      end

      it "starts when dropping a dead question can't be saved; the next save writes the drop" do
        session.pending_question = { id: "q1", question: "Which?", options: %w[a b] }
        session.save(state_dir: tmpdir)
        saves_fail!

        start_worker(poll_interval: 5)

        # Then its start's own save (the updated_at stamp).
        expect(failed_saves).to eq(%i[dead_question worker_start])
        expect(engine.session.pending_question).to be_nil
        expect(@thread).to be_alive

        saves_fail!(false)
        post_turn("one")
        expect(next_turn&.first).to eq("one")
        wait_for("the dropped question to be saved") { Samagotchi::Session.load(session.id, state_dir: tmpdir).pending_question.nil? }
      end

      it "stays up when its first prompt's turn can't be saved" do
        session.messages = []
        session.last_prompt = "first"
        session.save(state_dir: tmpdir)
        saves_fail!

        start_worker(poll_interval: 5)

        # The turn's own saves fail too: the one before it keeps it from
        # beginning (logged as turn_not_begun), the worker stays up.
        wait_for("the turn's save to fail") { failed_saves.include?(:turn) }
        expect(failed_saves).to eq(%i[worker_start turn])
        expect(@thread).to be_alive

        saves_fail!(false)
        post_turn("two")
        expect(next_turn&.first).to eq("two")
        # Handed back to its sender: a later worker won't run it again.
        wait_for("the failed first turn to be saved") do
          !Samagotchi::WorkerInbound.initial_prompt_pending?(Samagotchi::Session.load(session.id, state_dir: tmpdir))
        end
      end

      describe "with an answer to write (SessionInbox.write_output)" do
        before do
          @outputs_fail = false
          allow(Samagotchi::SessionInbox).to receive(:write_output).and_wrap_original do |original, *args, **kwargs|
            raise Errno::ENOSPC if @outputs_fail

            original.call(*args, **kwargs)
          end
        end

        # Each turn answers "answer to <prompt>", then the disk is as the block leaves it.
        def answer_turns(&)
          allow(engine).to receive(:run_turn) do |turn_session, prompt, **kwargs|
            answer = "answer to #{prompt}"
            turn_session.messages += [{ role: "user", content: prompt }, { role: "model", content: answer }]
            turn_session.status = Samagotchi::Session::STATUS_IDLE
            yield
            turns << [prompt, mono, kwargs]
            instance_double(Samagotchi::LLM::ModelResult, output: answer, canceled?: false, resumable?: false)
          end
        end

        def saved_answers
          Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.filter_map { |m| m[:content] if m[:role] == "model" }
        end

        it "keeps running when neither the answer nor the turn can be written; the next turn's save has both answers" do
          disk_full = true
          answer_turns do
            @outputs_fail = disk_full
            saves_fail!(disk_full)
          end
          start_worker(poll_interval: 5)

          post_turn("one")
          expect(next_turn&.first).to eq("one")
          wait_for("the turn's end to fail or stop the worker") { failed_saves.include?(:turn) || !@thread.alive? }
          expect(@thread).to be_alive
          expect(failed_saves).to eq(%i[output turn])
          expect(saved_answers).to be_empty

          disk_full = false
          saves_fail!(false)
          post_turn("two")
          expect(next_turn&.first).to eq("two")
          wait_for("both answers to be saved") { saved_answers == ["answer to one", "answer to two"] }
          expect(@thread).to be_alive
        end

        it "still saves the turn when only the answer's file can't be written" do
          answer_turns { @outputs_fail = true }
          start_worker(poll_interval: 5)

          post_turn("one")
          expect(next_turn&.first).to eq("one")
          wait_for("the turn to be saved or the worker to stop") { saved_answers == ["answer to one"] || !@thread.alive? }
          expect(@thread).to be_alive
          expect(saved_answers).to eq(["answer to one"])
          expect(failed_saves).to eq([:output])
        end
      end
    end

    it "names a turn's reply after its input's enqueued_id, so a wait for that turn finds it" do
      answered = instance_double(Samagotchi::LLM::ModelResult, output: "the answer", canceled?: false, resumable?: false)
      # Idle again as the Engine leaves it, or the wait gives the session
      # its settle time (ReplyWait::SETTLE_SECONDS) to go idle.
      allow(engine).to receive(:run_turn) do |turn_session, *|
        turn_session.status = Samagotchi::Session::STATUS_IDLE
        answered
      end
      start_worker

      ack = JSON.parse(post_turn("hi").body)
      result = Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 2, poll_interval: 0.02,
                                                      turn: ack["enqueued_id"])
      expect(result.to_h).to include(status: :done, text: "the answer")
      expect(result.file).to end_with("-#{ack["enqueued_id"]}.txt")
    end

    # The prompt a session was created with is not an input file, but its
    # turn has the id spawn_session gave it, so a wait can name it (chi send
    # --new --wait, chi web's create).
    it "runs the first prompt as a turn with the id the session was created with" do
      session.last_prompt = "the first thing"
      session.first_turn_id = "first-1"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      answered = instance_double(Samagotchi::LLM::ModelResult, output: "the answer", canceled?: false, resumable?: false)
      allow(engine).to receive(:run_turn) do |turn_session, *|
        turn_session.status = Samagotchi::Session::STATUS_IDLE
        answered
      end
      start_worker

      result = Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 2, poll_interval: 0.02,
                                                      turn: "first-1", queued: true)
      expect(result.to_h).to include(status: :done, text: "the answer")
      expect(result.file).to end_with("-first-1.txt")
    end

    it "runs the first prompt with its sender's origin (a delegating parent's), its turn id kept" do
      session.last_prompt = "/model Qwen3-14B"
      session.first_turn_id = "first-1"
      session.first_turn_client_id = "delegate:1234abcd"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      start_worker

      prompt, _, kwargs = next_turn
      expect(prompt).to eq("/model Qwen3-14B")
      expect(kwargs[:origin]).to eq(Samagotchi::TurnOrigin.new(client_id: "delegate:1234abcd", enqueued_id: "first-1"))
    end

    it "runs the first prompt for the surface it was sent from (a forwarded voice message)" do
      session.last_prompt = "the first thing"
      session.first_turn_id = "first-1"
      session.first_turn_reply_for = Samagotchi::ReplyFor.parse("voice").to_file
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      start_worker

      expect(next_turn.last[:reply_for]).to eq(Samagotchi::ReplyFor.parse("voice"))
    end

    it "records a turn that failed before the Engine began it as last_turn, so a wait ends with no_reply" do
      allow(engine).to receive(:run_turn).and_raise(RuntimeError, "boom before the turn")
      start_worker
      baseline = Samagotchi::ReplyWait.baseline_of(Samagotchi::Session.load(session.id, state_dir: tmpdir))

      post_turn("hi")
      wait_for("the failed turn's note, idle") do
        s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        s.status == "idle" && Samagotchi::TurnNote.trailing_index(s.messages)
      end

      saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      expect(saved.last_turn.to_file).to include("outcome" => "failed", "origin" => "client")
      result = Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 1, poll_interval: 0.02,
                                                      baseline: baseline)
      expect(result.to_h).to include(status: :no_reply, outcome: "failed")
    end

    describe "an archived session (ArchiveStore)" do
      def archived? = Samagotchi::ArchiveStore.archived?(session_dir)

      before { Samagotchi::ArchiveStore.archive(session.id, state_dir: tmpdir) }

      %w[web:tab1 tui:4242 cli:send].each do |client_id|
        it "comes back to the lists on a prompt from #{client_id}" do
          start_worker(poll_interval: 0.02)
          Samagotchi::SessionManager.write_turn_input(session.id, prompt: "hi", client_id: client_id, state_dir: tmpdir)

          expect(next_turn&.first).to eq("hi")
          expect(archived?).to be(false)
        end
      end

      %w[delegate:1234abcd plugin].each do |client_id|
        it "stays archived on a turn from #{client_id}" do
          start_worker(poll_interval: 0.02)
          Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: client_id, state_dir: tmpdir)

          expect(next_turn&.first).to eq("task")
          expect(archived?).to be(true)
        end
      end

      # A person's session saves no sender for its first prompt (nor did
      # one from before the field): the owner's (ClientId::FIRST_PROMPT).
      it "comes back to the lists on its own first prompt" do
        session.messages = []
        session.last_prompt = "first"
        session.status = Samagotchi::Session::STATUS_RUNNING
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 0.02)

        expect(next_turn&.first).to eq("first")
        expect(archived?).to be(false)
      end

      it "stays archived on a reminder turn" do
        allow(engine).to receive(:reminders_due?).and_return(true)
        start_worker(poll_interval: 5)
        @reminder_callback.call(["stretch"])

        expect(next_turn&.first).to be_nil
        expect(archived?).to be(true)
      end

      it "comes back when the user steers into a delegate's turn" do
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          Samagotchi::SessionManager.write_turn_input(session.id, prompt: "also this", client_id: "web:tab1", state_dir: tmpdir)
          turns << [prompt, mono, kwargs[:pending_input].call]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "delegate:1234abcd", state_dir: tmpdir)

        expect(next_turn&.last).to eq([Samagotchi::Steer::Line.new(text: "also this", source: nil)])
        expect(archived?).to be(false)
      end
    end

    # A crash before the turn's next save keeps it (TurnCheckpoint's save).
    it "saves the mark of a turn nobody is there for before the turn runs" do
      allow(engine).to receive(:run_turn) do |_session, prompt, **|
        turns << [prompt, mono, Samagotchi::Session.load(session.id, state_dir: tmpdir).unattended]
        result
      end
      start_worker(poll_interval: 0.02)
      marks = ["system:schedule:s1", "task:t1", "web:x"].map do |client_id|
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: client_id, state_dir: tmpdir)
        next_turn&.last
      end
      expect(marks).to eq([true, true, nil])
    end

    describe "#pending_input_drain" do
      it "tells the question desk that somebody is there only for a person's line" do
        heard = []
        allow(engine).to receive(:person_here) { heard << :here }
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          counts = ["plugin", "delegate:abcd1234", "agent:claude", "web:x"].map do |client_id|
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "line", client_id: client_id)
            waiting = kwargs[:input_waiting].call(person: true)
            kwargs[:pending_input].call
            [waiting, heard.size]
          end
          turns << [prompt, mono, counts]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "schedule:s1", state_dir: tmpdir)

        expect(next_turn&.last).to eq([[false, 0], [false, 0], [false, 0], [true, 1]])
      end

      it "keeps each merged line's sender as a Steer::Line source, and the merge saves it" do
        senders = ["cli:send", "delegate:abcd1234", "web:x", "plugin", nil]
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          senders.each_with_index do |client_id, index|
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "line #{index}", client_id: client_id)
          end
          turns << [prompt, mono, kwargs[:pending_input].call]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", state_dir: tmpdir)

        lines = next_turn&.last
        expect(lines.map(&:source)).to eq(["chi_send", "parent_agent", nil, "plugin_send", nil])
        expect(lines.map(&:text)).to eq(["line 0", "line 1", "line 2", "line 3", "line 4"])

        conversation = []
        Samagotchi::Steer.inject!(conversation, -> { lines.first(1) }, iteration: 1, emit: ->(_) {}, cancel_controller: nil)
        expect(conversation).to eq([{ role: "user", kind: "input", source: "chi_send", content: "line 0", at: message_at }])
      end

      # A kill at any point leaves the message in a claimed file or in the
      # conversation, with its id on the mark (LeftInputs reads both).
      it "saves what it merges, then records each into the turn's enqueued_id (input/merged/), then deletes the claimed files" do
        engine.session = session
        allow(engine).to receive(:live_conversation).and_return([{ role: "user", content: "task" }])
        merged_into = -> { Samagotchi::SessionInbox.merged_into(session_dir, "m1")&.into }
        seen = []
        allow(Samagotchi::SessionInbox).to receive(:mark_merged).and_wrap_original do |original, *args, **kwargs|
          saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          seen << [:record, saved.messages.last[:content], saved.interrupted_turn.merged, Samagotchi::SessionInbox.claimed_input?(session_dir, "m1")]
          original.call(*args, **kwargs)
        end
        allow(FileUtils).to receive(:rm_f).and_wrap_original do |original, paths, *rest|
          seen << [:delete, paths.size, merged_into.call] if paths.is_a?(Array) && paths.any? { |path| path.end_with?(".json.processing") }
          original.call(paths, *rest)
        end
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          if prompt == "task"
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer", client_id: "cli:send", enqueued_id: "m1")
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "no id", client_id: "cli:send")
          end
          turns << [prompt, mono, kwargs[:pending_input].call]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", enqueued_id: "host-1",
                                                                state_dir: tmpdir)

        expect(next_turn&.last&.map(&:text)).to eq(["steer", "no id"])
        expect(seen).to eq([[:record, "steer\n\nno id", ["m1"], true], [:delete, 2, "host-1"]])
        merged_dir = File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR, Samagotchi::SessionInbox::MERGED_DIR)
        expect(Dir.children(merged_dir)).to eq(["m1"])
        expect(merged_into.call).to eq("host-1")
        expect(Samagotchi::SessionInbox.claimed_input?(session_dir, "m1")).to be(false)
        expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, "m1")).to be_nil
      end

      it "leaves no claimed file when the boundary fails, and hands the text back" do
        restored = Queue.new
        engine.event_log.subscribe(observer: ->(event) { restored << event[:prompt] if event[:type] == :prompt_restored })
        allow(engine).to receive(:live_conversation).and_raise("broken")
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer", client_id: "cli:send", enqueued_id: "m1") if prompt == "task"
          kwargs[:pending_input].call
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", enqueued_id: "host-1", state_dir: tmpdir)

        expect(Array.new(2) { pop!(restored, "a restored prompt") }).to eq(%w[task steer])
        expect(Samagotchi::SessionInbox.claimed_input?(session_dir, "m1")).to be(false)
      end

      it "drops a fallback file whose next-step steer was already merged" do
        allow(engine.turn_state).to receive(:claim_enqueued_id).and_call_original
        allow(engine.turn_state).to receive(:claim_enqueued_id).with("m1").and_return(true)
        allow(Samagotchi::Log).to receive(:info).and_call_original
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          if prompt == "task"
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer", enqueued_id: "m1", now: Time.at(1))
            merged = kwargs[:pending_input].call
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "fallback", enqueued_id: "m1", now: Time.at(2))
          end
          turns << [prompt, mono, [*merged, *kwargs[:pending_input].call]]
          Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", enqueued_id: "host-1",
                                                               state_dir: tmpdir)

        expect(next_turn&.last&.map(&:text)).to eq(["steer"])
        expect(Samagotchi::SessionInbox.merged_into(session_dir, "m1")&.into).to eq("host-1")
        expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
        expect(Samagotchi::Log).to have_received(:info).with(:worker, "duplicate_input_dropped", enqueued_id: "m1")
      end

      it "records no merge for a turn without an enqueued_id (a wait for the input infers it)" do
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer", client_id: "cli:send", enqueued_id: "m1") if prompt == "task"
          turns << [prompt, mono, kwargs[:pending_input].call]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", state_dir: tmpdir)

        expect(next_turn&.last&.map(&:text)).to eq(["steer"])
        expect(Samagotchi::SessionInbox.merged_into(session_dir, "m1")).to be_nil
      end

      it "gives the turn an input_waiting: probe that peeks at a next-step line, true until the drain merges it" do
        seen = Queue.new
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          if prompt == "task"
            probe = kwargs[:input_waiting]
            before = probe.call
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "later", client_id: "web:x", delivery: "queue", now: next_stamp)
            queued_only = probe.call
            file = Samagotchi::SessionInbox.write_input(session_dir, prompt: "hi", client_id: "cli:send", now: next_stamp)
            waiting = probe.call
            still_there = File.exist?(file)
            merged = kwargs[:pending_input].call.map(&:text)
            seen << [before, queued_only, waiting, still_there, merged, probe.call]
          end
          turns << [prompt, mono]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", state_dir: tmpdir)

        expect(pop!(seen, "the turn's probes")).to eq([false, false, true, true, ["hi"], false])
      end

      it "skips a queued line without stopping at it: a later line merges, the queued one runs after as its own turn" do
        merged = Queue.new
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          if prompt == "task"
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "later one", client_id: "web:x", delivery: "queue", now: next_stamp)
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "later two", client_id: "cli:send", delivery: "queue", now: next_stamp)
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "now please", client_id: "web:x", now: next_stamp)
            merged << kwargs[:pending_input].call
          end
          turns << [prompt, mono]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "task", client_id: "web:x", state_dir: tmpdir)

        expect(pop!(merged, "the turn's merge").map(&:text)).to eq(["now please"])
        expect(Array.new(3) { next_turn&.first }).to eq(["task", "later one", "later two"])
      end

      it "never puts a skipped queued line into the checkpoint" do
        merging = []
        allow_any_instance_of(Samagotchi::TurnCheckpoint).to receive(:boundary).and_wrap_original do |original, conversation, **kwargs|
          merging << kwargs[:merging].map(&:text)
          original.call(conversation, **kwargs)
        end
        merged = Queue.new
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          if prompt == "task"
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "queued", delivery: "queue", now: next_stamp)
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer", now: next_stamp)
            merged << kwargs[:pending_input].call
          end
          turns << [prompt, mono]
          result
        end
        start_worker(poll_interval: 0.02)
        Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "task", state_dir: tmpdir)

        expect(pop!(merged, "the turn's merge").map(&:text)).to eq(["steer"])
        expect(merging).to include(["steer"])
        expect(merging.flatten).not_to include("queued")
        expect(Array.new(2) { next_turn&.first }).to eq(%w[task queued])
      end

      # A reminder turn that is the worker's first turn: no prompt turn set
      # up the merge list before it, and the drain must still hand the line
      # over (it claims and deletes the input file first).
      it "merges a line into a reminder turn that is the worker's first turn" do
        allow(engine).to receive(:reminders_due?).and_return(true)
        allow(engine).to receive(:run_turn) do |_session, prompt, **kwargs|
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer me", client_id: "web:x")
          turns << [prompt, mono, kwargs[:pending_input].call]
          result
        end
        start_worker(poll_interval: 60)
        @reminder_callback.call(["stretch"])

        expect(next_turn&.last).to eq([Samagotchi::Steer::Line.new(text: "steer me", source: nil)])
      end
    end

    it "runs a turn posted while another runs right after it" do
      release = Queue.new
      allow(engine).to receive(:run_turn) do |_session, prompt, **|
        turns << [prompt, mono]
        release.pop if prompt == "one"
        result
      end
      start_worker(poll_interval: 5)

      post_turn("one")
      expect(next_turn&.first).to eq("one")
      post_turn("two")
      released_at = mono
      release << true

      prompt, started_at = next_turn
      expect(prompt).to eq("two")
      # Well under the 5 s poll: the queued turn starts on release, not on the
      # next poll (0.3 s flaked on a loaded CI runner at 0.3007 s).
      expect(started_at - released_at).to be < time_bound(2.0, below: 5)
    end

    it "logs what ended it when a turn's input fails past its own handling (then marks the session)" do
      log = File.join(tmpdir, "chi.log")
      Samagotchi::Log.configure(path: log)
      allow_any_instance_of(described_class).to receive(:run_input_file).and_raise(JSON::GeneratorError, "source sequence is illegal/malformed utf-8")
      start_worker(poll_interval: 0.05)

      post_turn("one")

      expect(join!(@thread, "the worker").value).to eq(:crashed)
      record = File.open(log) { |io| Samagotchi::LogLine.each_record(io).find { |r| r.event == "crashed" } }
      expect(record.to_h).to include(level: "ERROR", tag: "worker")
      expect(record.fields).to include("error" => "JSON::GeneratorError")
      expect(record.payload).to match(/worker\.rb:\d+:in [`'](Samagotchi::Worker#)?run(_loop)?'/) # 3.3: `run_loop', 3.4+: 'Samagotchi::Worker#run_loop'
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).to eq("error")
    end

    describe "a session file a newer chi saved" do
      def newer_writer_records(log)
        File.open(log) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.event == "newer_writer" } }
      end

      def start_on(written_by)
        path = Samagotchi::Session.session_file(session.id, state_dir: tmpdir)
        File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("written_by" => written_by)))
        log = File.join(tmpdir, "chi.log")
        Samagotchi::Log.configure(path: log)
        start_worker
        log
      end

      it "logs newer_writer once as the worker starts" do
        records = newer_writer_records(start_on("999.0.0"))
        expect(records.size).to eq(1)
        expect(records.first.to_h).to include(level: "WARN", tag: "worker")
        expect(records.first.fields).to include("written_by" => "999.0.0", "version" => Samagotchi::VERSION)
      end

      it "logs nothing for a file this chi's version saved" do
        log = start_on(Samagotchi::VERSION)
        expect(File.exist?(log) ? newer_writer_records(log) : []).to be_empty
      end
    end

    it "still exits on a stop marked on disk" do
      start_worker(poll_interval: 0.05)

      Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)

      expect(join!(@thread, "the worker").value).to eq(:stopped)
    end

    it "still leaves when idle" do
      start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002)

      expect(join!(@thread, "the worker").value).to eq(:idle_exit)
      expect(File.exist?(sidecar)).to be(false)
    end

    # The check and the closed intake are one step of the event log; the
    # Bridge's stop (it waits up to a second for requests it is answering)
    # comes after the log is let go, so a request waiting on it isn't held.
    it "stops its Bridge outside the event log as it idle-exits" do
      held = []
      allow_any_instance_of(Samagotchi::Bridge).to receive(:stop).and_wrap_original do |original, *args|
        held << engine.event_log.held?
        original.call(*args)
      end
      start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002)

      expect(join!(@thread, "the worker").value).to eq(:idle_exit)
      expect(held).not_to be_empty
      expect(held).to all(be(false))
    end

    # A recap tick emits under the event log, which #leave_idle holds as it
    # stops the idle jobs: a stop that joined would wait out
    # IdleScheduler::STOP_JOIN_SECONDS and then kill the tick mid-emit. Not
    # joined, the tick's emit goes through once the log is let go.
    it "stops the idle jobs as it idle-exits without waiting for a tick that needs the event log" do
      entered = Queue.new
      go = Queue.new
      emitted = Queue.new
      events = engine
      job = Object.new
      job.define_singleton_method(:tick) do
        entered << true
        SpecWaiting.pop!(go, "the worker to stop the idle jobs", timeout: 30)
        events.synchronize_events { emitted << :recap }
      end
      scheduler = Samagotchi::IdleScheduler.new(jobs: [job], interval: 60)
      engine.instance_variable_set(:@idle_scheduler, scheduler)
      allow(engine).to receive(:stop_idle).and_wrap_original do |original, **kwargs|
        go << true
        original.call(**kwargs)
      end
      scheduler.start
      ticking = scheduler.instance_variable_get(:@thread)
      pop!(entered, "the recap tick")

      start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002)

      expect(join!(@thread, "the worker's idle exit").value).to eq(:idle_exit)
      expect(pop!(emitted, "the tick's emit, after the worker let the event log go")).to eq(:recap)
      # The teardown's Engine#shutdown joined it.
      expect(ticking).not_to be_alive
    ensure
      go << true
    end

    it "shuts its Engine down as it idle-exits: the plugins' services stop" do
      stopped = []
      services = engine.instance_variable_get(:@services)
      services.add(Samagotchi::Plugin::Service.new("b:srv") { |svc| svc.on_stop { stopped << :srv } }).value
      start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002)

      expect(join!(@thread, "the worker").value).to eq(:idle_exit)
      expect(stopped).to eq([:srv])
    end

    it "shuts its Engine down when it crashes" do
      allow(engine).to receive(:shutdown).and_call_original
      allow(Samagotchi::SessionInbox).to receive(:find_new_input_files).and_raise(RuntimeError, "boom")
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5)
      expect(worker.run).to eq(:crashed)
      expect(engine).to have_received(:shutdown)
    end

    # From its turn's first line the turn's checkpoint has the prompt: queued
    # again too, it would be in the conversation twice.
    it "queues no first prompt again whose turn had begun, though nothing of it is in the conversation" do
      session.messages = []
      session.last_prompt = "first"
      session.first_turn_id = "f1"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      allow(engine).to receive(:run_turn).and_raise("no turn")
      allow(engine).to receive(:fail_turn_not_begun).and_raise("boom")
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5)

      expect(worker.run).to eq(:crashed)
      expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir)).to have_attributes(status: "error", last_prompt: "boom")
    end

    it "makes no folder again for a session deleted under it, its first prompt still waiting" do
      session.messages = []
      session.last_prompt = "first"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5)
      allow(worker).to receive(:run_loop) do
        FileUtils.rm_rf([session_dir, Samagotchi::Session.session_file(session.id, state_dir: tmpdir)])
        raise "boom"
      end
      expect { worker.run }.to raise_error(Samagotchi::Session::NotFound)
      expect(Dir.exist?(File.join(session_dir, "input"))).to be(false)
    end

    # A signal while the worker starts is no crash: the loop's first look
    # leaves for it, and the teardown runs once.
    it "leaves for a signal that came during its start, tearing down once" do
      signals = Samagotchi::WorkerSignals.new(hard_exit: -> {})
      allow_any_instance_of(described_class).to receive(:build_engine).and_wrap_original do |original, *args|
        signals.fire("TERM")
        original.call(*args)
      end
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5, signals: signals,
                                   owner_lock: hold_worker(session_dir))
      expect(worker).to receive(:teardown).once.and_call_original

      expect(worker.run).to eq(:signal)
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).not_to eq("error")
      # The signal's own thread ends once it sees the loop left.
      Samagotchi::BackgroundThread.list(name: "signal:TERM").each { |thread| join!(thread, "the signal's thread") }
    end

    # The start and the Bridge's serve run under the loop's rescue and
    # teardown: a raise there is a crash like one in the loop.
    it "crashes, then tears down, when the Bridge's serve raises" do
      allow(engine).to receive(:shutdown).and_call_original
      allow_any_instance_of(described_class).to receive(:announce_session_warnings).and_raise(RuntimeError, "serve failed")
      lock = hold_worker(session_dir)
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5, owner_lock: lock)

      expect(worker.run).to eq(:crashed)
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).to eq("error")
      expect(engine).to have_received(:shutdown)
      expect(Samagotchi::OwnerLock.owner(session_dir)).to have_attributes(leaving?: true)
      expect(File.exist?(sidecar)).to be(false)
    end

    it "crashes, the lock marked leaving, when the start raises before the Engine is built" do
      allow_any_instance_of(described_class).to receive(:build_engine).and_raise(RuntimeError, "no engine")
      lock = hold_worker(session_dir)
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0, poll_interval: 5, owner_lock: lock)

      expect(worker.run).to eq(:crashed)
      expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).to eq("error")
      expect(Samagotchi::OwnerLock.owner(session_dir)).to have_attributes(leaving?: true)
    end

    it "writes a recap as it idle-exits" do
      session.model_name = "Qwen3-14B"
      session.save(state_dir: tmpdir)
      allow(engine).to receive(:write_recap_now)
      start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002)

      expect(join!(@thread, "the worker").value).to eq(:idle_exit)
      expect(engine).to have_received(:write_recap_now)
    end

    # WorkerSignals fired by hand: the rspec process traps nothing.
    describe "a signal (TERM, HUP, INT)" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:events) { Queue.new }
      let(:in_turn) { Queue.new }
      let(:release) { Queue.new }
      let(:exits) { [] }
      let(:signals) { Samagotchi::WorkerSignals.new(hard_exit: -> { exits << :hard_exit }) }
      let(:steps) do
        [{ role: "model", content: "", tool_calls: [{ id: "c1", name: "execute", arguments: {} }] },
         { role: "tool_response", content: "[execute]\nstep1", tool_call_id: "c1" }]
      end

      before do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        # One tool step, then the turn runs until it is canceled (or, for
        # "stubborn", until released: a tool that ignores the cancel).
        allow(backend).to receive(:complete) do |messages:, cancel_controller:, **kwargs|
          prompt = messages.last[:content]
          turns << [prompt, mono, kwargs]
          conversation = messages + steps
          in_turn << prompt
          if prompt == "stubborn"
            release.pop
          elsif prompt == "answered"
            next Samagotchi::LLM::ModelResult.new(text: "ANSWER", conversation: conversation + [{ role: "model", content: "ANSWER" }],
                                                  exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
          else
            SpecWaiting.wait_for("the turn to be canceled", timeout: 30) { cancel_controller.cancelled? }
          end
          Samagotchi::LLM::ModelResult.new(text: "", conversation: conversation, exhausted: false, pending_tool_calls: false,
                                           tool_activity: [], canceled: true, cancellation_reason: cancel_controller.reason)
        end
        engine.subscribe(observer: ->(event) { events << event })
      end

      def seen_events
        list = []
        list << events.pop until events.empty?
        list
      end

      def saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)

      it "writes a thread snapshot immediately before the hard exit" do
        order = []
        hard_exit_signals = Samagotchi::WorkerSignals.new(hard_exit: -> { order << :hard_exit })
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                     signals: hard_exit_signals, signal_grace: [0, 0, 0])
        expect(Samagotchi::Log).to(receive(:info).with(
          :worker, "threads_at_hard_exit", payload: kind_of(String)
        ).once { order << :snapshot_record })

        worker.send(:signal_hard_exit)

        expect(order).to eq(%i[snapshot_record hard_exit])
      end

      it "does not hard-exit when its thread is killed during the delay" do
        order = []
        hard_exit_signals = Samagotchi::WorkerSignals.new(hard_exit: -> { order << :hard_exit })
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                     signals: hard_exit_signals, signal_grace: [0, 0, 0])
        sleeping = Queue.new
        allow(worker).to receive(:sleep) { sleeping << true; Queue.new.pop }
        hard_exit_thread = Thread.new { worker.send(:signal_hard_exit) }
        hard_exit_thread.report_on_exception = false
        pop!(sleeping, "the hard-exit delay")

        hard_exit_thread.kill
        hard_exit_thread.join

        expect(order).to be_empty
      ensure
        hard_exit_thread&.kill
        hard_exit_thread&.join
      end

      it "reaches the hard exit when the thread snapshot blocks" do
        stub_const("Samagotchi::Worker::SignalGracePart::HARD_EXIT_SNAPSHOT_SECONDS", 0.02)
        order = []
        hard_exit_signals = Samagotchi::WorkerSignals.new(hard_exit: -> { order << :hard_exit })
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                     signals: hard_exit_signals, signal_grace: [0, 0, 0])
        gate = Queue.new
        snapshot_threads = Queue.new
        allow(Samagotchi::BackgroundThread).to receive(:log_snapshot) do
          snapshot_threads << Thread.current
          gate.pop
        end
        hard_exit_thread = Thread.new { worker.send(:signal_hard_exit) }
        hard_exit_thread.report_on_exception = false
        snapshot_thread = pop!(snapshot_threads, "the blocked thread snapshot")

        wait_for("the hard exit during the blocked thread snapshot", timeout: 1) do
          order == [:hard_exit]
        end
      ensure
        gate << true
        join!(snapshot_thread, "the thread snapshot") if snapshot_thread
        join!(hard_exit_thread, "the hard exit") if hard_exit_thread
      end

      it "reaches the hard exit when the thread snapshot raises" do
        order = []
        hard_exit_signals = Samagotchi::WorkerSignals.new(hard_exit: -> { order << :hard_exit })
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                     signals: hard_exit_signals, signal_grace: [0, 0, 0])
        allow(Samagotchi::BackgroundThread).to receive(:log_snapshot).and_raise(RuntimeError, "snapshot failed")

        worker.send(:signal_hard_exit)

        expect(order).to eq([:hard_exit])
      end

      it "stops the running turn as a Stop with reason signal, saves its work and leaves with :signal" do
        start_worker(poll_interval: 5, signals: signals)
        post_turn("long task")
        expect(pop!(in_turn, "the turn")).to eq("long task")

        signals.fire("TERM")

        expect(join!(@thread, "the worker").value).to eq(:signal)
        canceled = seen_events.find { |e| e[:type] == :turn_canceled }
        expect(canceled).to include(cancellation_reason: :signal)
        contents = saved.messages.map { |m| m[:content] }
        expect(contents).to include("long task", "[execute]\nstep1")
        expect(contents.last).to include("the previous turn was cancelled (signal")
        expect(saved.status).to eq("idle")
        expect(saved.last_turn).to have_attributes(outcome: "canceled", cancel_reason: "signal")
        expect(exits).to be_empty
      end

      it "leaves at once when idle" do
        start_worker(poll_interval: 60, signals: signals)

        signals.fire("HUP")

        expect(join!(@thread, "the worker").value).to eq(:signal)
        expect(turns).to be_empty
      end

      it "takes no new work once signalled: the next queued prompt stays in the inbox" do
        start_worker(poll_interval: 5, signals: signals)
        post_turn("first")
        expect(pop!(in_turn, "the turn")).to eq("first")
        Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "second", state_dir: tmpdir,
                                                                no_interrupt: true)

        signals.fire("TERM")

        expect(join!(@thread, "the worker").value).to eq(:signal)
        expect(turns.size).to eq(1)
        expect(Samagotchi::SessionInbox.find_new_input_files(session_dir).size).to eq(1)
      end

      it "leaves with :stopped when the session was stopped too (chi sessions stop), its turn saved" do
        start_worker(poll_interval: 5, signals: signals)
        post_turn("long task")
        expect(pop!(in_turn, "the turn")).to eq("long task")
        Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)

        signals.fire("TERM")

        expect(join!(@thread, "the worker").value).to eq(:stopped)
        expect(saved.messages.map { |m| m[:content] }).to include("[execute]\nstep1")
        expect(saved.status).to eq("stopped")
      end

      it "cuts a turn that hasn't ended within the grace: saves the session, raises the signal in the loop, then the hard exit" do
        start_worker(poll_interval: 5, signals: signals, signal_grace: [0.3, 0.1, 0.2])
        post_turn("stubborn")
        expect(pop!(in_turn, "the turn")).to eq("stubborn")

        signals.fire("TERM")

        expect(death_of(@thread)&.signm).to eq("SIGTERM")
        wait_for("the hard exit", timeout: 2) { exits == [:hard_exit] }
        # Saved as it was: running, with the turn's checkpoint (here, before
        # any boundary: the prompt, marked at iteration 0).
        expect(saved.status).to eq("running")
        expect(saved.messages.last).to include(role: "user", content: "stubborn")
        expect(saved.interrupted_turn).to have_attributes(iteration: 0)
        # The id its run_turn got: a card's place counts from it (CardStore).
        started = seen_events.find { |e| e[:type] == :turn_started }
        expect(saved.messages.last[:turn_id]).to be_a(String).and eq(started[:turn_id])
      end

      it "lets a turn that ended run its after_turn hooks past the grace (no cancel), its display kept" do
        engine.hooks.register(:after_turn) do |event|
          in_turn << :hook
          sleep 0.3 # sleep-ok: a slow hook, past the 0.1 s grace
          event[:present].call { |text| "#{text} (shown)" }
        end
        # The worker's own end of the turn, past the hooks, outlasts a
        # SIGNAL_RETRY: the turn no longer runs, the loop hasn't left yet.
        allow(Samagotchi::SessionInbox).to receive(:write_output).and_wrap_original do |original, *args, **options|
          sleep 0.15 # sleep-ok: the worker's slow end of the turn, past a SIGNAL_RETRY
          original.call(*args, **options)
        end
        start_worker(poll_interval: 5, signals: signals, signal_grace: [0.1, 0.1, 5])
        post_turn("answered")
        expect(pop!(in_turn, "the turn")).to eq("answered")
        expect(pop!(in_turn, "the after_turn hook")).to eq(:hook)

        signals.fire("TERM")

        expect(death_of(@thread)).to be_nil
        expect(@thread.value).to eq(:signal) if @thread
        expect(seen_events.map { |e| e[:type] }).not_to include(:turn_canceled)
        expect(saved.messages.last).to include(content: "ANSWER", display: "ANSWER (shown)")
        expect(exits).to be_empty
      end

      it "never raises into the worker's start: a grace that runs out before the loop starts waits for it" do
        allow(engine).to receive(:start_idle) do
          signals.fire("TERM")
          sleep 0.15 # sleep-ok: a slow start, past the 0.05 + 0.05 s graces
        end
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir, idle_exit_minutes: 0,
                                     poll_interval: 5, signals: signals, signal_grace: [0.05, 0.05, 5])
        @thread = Thread.new { worker.run }
        @thread.report_on_exception = false

        expect(death_of(@thread)).to be_nil
        expect(@thread.value).to eq(:signal)
        expect(exits).to be_empty
      end

      it "runs its teardown whole even when the signal is raised meanwhile (it comes after)" do
        torn = []
        allow(engine).to receive(:shutdown) do
          run_thread = Thread.current
          Thread.new { run_thread.raise(SignalException.new("TERM")) }.join
          sleep 0.05 # sleep-ok: the teardown still runs as the raise is due
          torn << :engine
        end
        start_worker(poll_interval: 5, signals: signals)

        signals.fire("TERM")

        expect(death_of(@thread)&.signm).to eq("SIGTERM")
        expect(torn).to eq([:engine])
        expect(File.exist?(sidecar)).to be(false) # the Bridge stopped after it
      end

      it "marks its owner lock leaving before its teardown stops the Bridge, so a closed port never reads Live" do
        lock = hold_worker(session_dir)
        start_worker(poll_interval: 5, signals: signals, owner_lock: lock)
        seen = []
        allow(@worker.instance_variable_get(:@bridge)).to receive(:stop).and_wrap_original do |original, *args|
          seen << Samagotchi::OwnerLock.owner(session_dir)&.leaving?
          original.call(*args)
        end

        signals.fire("TERM")

        expect(join!(@thread, "the worker").value).to eq(:signal)
        expect(seen.first).to be(true)
        expect(Samagotchi::OwnerLock.owner(session_dir)).to be_leaving
      end

      it "brings the hard exit for a signal that comes after the loop left" do
        start_worker(poll_interval: 5, signals: signals, signal_grace: [3, 0.5, 0.1])
        signals.fire("TERM")
        expect(join!(@thread, "the worker").value).to eq(:signal)
        expect(exits).to be_empty

        signals.fire("TERM")

        wait_for("the hard exit", timeout: 2) { exits == [:hard_exit] }
      end

      it "saves one at a time: the grace's save waits for the worker's own" do
        start_worker(poll_interval: 5, signals: signals, signal_grace: [0.2, 0.1, 5])
        post_turn("stubborn")
        expect(pop!(in_turn, "the turn")).to eq("stubborn")
        inside = 0
        most = 0
        lock = Mutex.new
        # Inside Session#save's lock: the session file's writes overlap
        # only if two saves run at once.
        session_file = "#{engine.session.id}.json"
        allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, path, *args, **kwargs|
          next original.call(path, *args, **kwargs) unless File.basename(path) == session_file

          lock.synchronize { most = [most, inside += 1].max }
          sleep 0.2 # sleep-ok: a slow save, so two at once would overlap
          original.call(path, *args, **kwargs).tap { lock.synchronize { inside -= 1 } }
        end
        worker_save = Thread.new { @worker.send(:save_session) }

        signals.fire("TERM")

        expect(death_of(@thread)).to be_a(SignalException)
        join!(worker_save, "the worker's own save")
        expect(most).to eq(1)
      end

      it "skips most of the grace on a second signal" do
        start_worker(poll_interval: 5, signals: signals, signal_grace: [30, 0.1, 0.1])
        post_turn("stubborn")
        expect(pop!(in_turn, "the turn")).to eq("stubborn")

        signals.fire("TERM")
        signals.fire("TERM")

        expect(death_of(@thread)).to be_a(SignalException)
      end
    end

    # Every way out closes the Bridge's intake, the owner lock marked leaving
    # first, before the Engine's shutdown: a request then starts no thread
    # the shutdown's join misses, and a client that finds the port shut
    # reads Leaving, never Live.
    describe "the teardown's intake (signal, crash, stop)" do
      let(:signals) { Samagotchi::WorkerSignals.new(hard_exit: -> {}) }
      let(:ran) { Queue.new }

      before do
        engine.command_registry.register("/pp", "private", anytime: true, private_command: true, source: "b") do |_args|
          ran << :ran
          "pp ran"
        end
      end

      # A held POST /command on a fresh connection: its code, or the error
      # a closed port answers with.
      def post_held_fresh(line)
        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.start("127.0.0.1", port, open_timeout: 2, read_timeout: 5) do |http|
          request = Net::HTTP::Post.new("/session/#{session.id}/command", "Content-Type" => "application/json", **bridge_auth(sidecar))
          request.body = JSON.generate(line: line, client_id: "web:1", held: true)
          http.request(request).code
        end
      rescue Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError, Net::OpenTimeout, Net::ReadTimeout => e
        e.class
      end

      # What a client meets as the Engine's shutdown starts.
      def watch_shutdown
        at_shutdown = nil
        allow(engine).to receive(:shutdown).and_wrap_original do |original, *args, **kwargs|
          # The acceptor ends once the intake closed (on Linux, only once
          # #close_intake's wake reaches its select): a connect then meets
          # a closed port, never an accept still on its way.
          acceptor = @worker.instance_variable_get(:@bridge).instance_variable_get(:@accept_thread)
          # Recorded, not raised (a raise here would skip the teardown): an
          # intake still open keeps it running, and the example says so.
          ended = wait_until(timeout: 3) { !acceptor&.alive? } # wait-ok: asserted below as acceptor_ended
          at_shutdown ||= { acceptor_ended: ended, leaving: Samagotchi::OwnerLock.owner(session_dir)&.leaving?,
                            stopped: @worker.instance_variable_get(:@bridge).stopped?,
                            post: post_held_fresh("/pp x") }
          original.call(*args, **kwargs)
        end
        -> { at_shutdown }
      end

      {
        signal: proc do
          start_worker(poll_interval: 5, signals: signals, owner_lock: hold_worker(session_dir))
          signals.fire("TERM")
        end,
        crashed: proc do
          allow(engine).to receive(:start_init_tasks!).and_raise(RuntimeError, "init failed")
          start_worker(poll_interval: 5, owner_lock: hold_worker(session_dir))
        end,
        stopped: proc do
          start_worker(poll_interval: 5, owner_lock: hold_worker(session_dir))
          Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          @worker.instance_variable_get(:@waker).wake
        end
      }.each do |way, leave|
        it "is closed, the lock marked leaving, when the Engine's shutdown starts (#{way})" do
          at_shutdown = watch_shutdown

          instance_exec(&leave)

          expect(join!(@thread, "the worker").value).to eq(way)
          # Refused, never answered: the error a closed port gives (a reset
          # or an EOF on a slow runner), the handler never run.
          expect(at_shutdown.call).to match(acceptor_ended: be_truthy, leaving: true, stopped: true,
                                            post: satisfy { |post| [Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError].include?(post) })
          expect(ran).to be_empty
        end
      end
    end

    # The leave paths: the lock says leaving before the port can be found
    # shut, with the leave's own wait (not the teardown's, which comes after).
    describe "a leave's intake (idle exit, /exit, restart)" do
      let(:at_close) { [] }

      before do
        allow_any_instance_of(Samagotchi::Bridge).to receive(:close_intake).and_wrap_original do |original, *args|
          owner = Samagotchi::OwnerLock.owner(session_dir)
          at_close << [owner&.leaving?, owner&.leave_wait]
          original.call(*args)
        end
        allow(Samagotchi::Log).to receive(:warn).and_call_original
        # A recap budget, so the restart's 0 and the teardown's wait both read apart.
        allow(engine).to receive(:recap_timeout).and_return(7.0)
      end

      def post_exit(**body)
        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                       JSON.generate(client_id: "tui:1", **body), "Content-Type" => "application/json", **bridge_auth(sidecar))
      end

      # The leave's own wait as its intake closes; then the teardown's mark,
      # which ends later, raises the lock's budget (a waiter meanwhile
      # doesn't time out while Engine#shutdown and the Bridge's stop run).
      def expect_marked_first(wait)
        expect(at_close.first).to eq([true, wait])
        expect(Samagotchi::OwnerLock.owner(session_dir)).to have_attributes(leaving?: true, leave_wait: described_class.teardown_leave_wait)
        expect(Samagotchi::Log).not_to have_received(:warn).with(:worker, a_string_matching(/mark_leaving|close_intake/), anything)
      end

      it "marks the lock before it closes on an idle exit" do
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0.002, owner_lock: hold_worker(session_dir))

        expect(join!(@thread, "the worker").value).to eq(:idle_exit)
        expect_marked_first(7.0)
      end

      it "marks the lock before it closes on /exit" do
        start_worker(poll_interval: 5, owner_lock: hold_worker(session_dir))

        expect(post_exit.code).to eq("200")
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        expect_marked_first(7.0)
      end

      it "marks the lock before it closes on a restart, with no wait (the teardown's budget after)" do
        start_worker(poll_interval: 5, owner_lock: hold_worker(session_dir))

        expect(post_exit(restart: true).code).to eq("200")
        expect(join!(@thread, "the worker").value).to eq(:restart)
        expect_marked_first(0.0)
      end

      # The leave's Bridge#stop (its graces) runs before the teardown: a
      # waiter meanwhile already reads the teardown's budget, not the
      # restart's 0.
      it "budgets the teardown's waits before a restart's leave stops the Bridge" do
        at_stop = []
        allow_any_instance_of(Samagotchi::Bridge).to receive(:stop).and_wrap_original do |original, *args|
          at_stop << Samagotchi::OwnerLock.owner(session_dir)&.leave_wait
          original.call(*args)
        end
        start_worker(poll_interval: 5, owner_lock: hold_worker(session_dir))

        expect(post_exit(restart: true).code).to eq("200")
        expect(join!(@thread, "the worker").value).to eq(:restart)
        expect(at_stop.first).to eq(described_class.teardown_leave_wait)
      end
    end

    describe "the running turn's checkpoint (TurnCheckpoint)" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:in_turn) { Queue.new }
      let(:release) { Queue.new }
      let(:earlier) { [{ role: "system", content: "sys" }, { role: "user", content: "earlier", display_refs: [{ "kind" => "file" }] }, { role: "model", content: "ok" }] }

      def step(n) = [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: "execute", arguments: {} }] },
                     { role: "tool_response", content: "[execute]\nstep#{n}", tool_call_id: "c#{n}" }]

      before do
        stub_const("Samagotchi::TurnCheckpoint::INTERVAL", 0)
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        # A loop: its conversation registered on the tool host, a boundary
        # (the drain) before each step, then it waits to be released.
        allow(backend).to receive(:complete) do |messages:, pending_input:, context:, **|
          conversation = messages.map(&:dup)
          engine_tool_host(engine).llm_context_turn = Samagotchi::LLMContextForget::Turn.new(conversation: conversation, context: nil, emit: nil,
                                                                                             turn_id: context.id)
          [1, 2].each do |n|
            Samagotchi::SessionInbox.write_input(session_dir, prompt: "steer me", client_id: "web:x") if n == @steer_at
            Samagotchi::Steer.inject!(conversation, pending_input, iteration: n, emit: ->(_) {}, cancel_controller: nil)
            conversation.concat(step(n))
          end
          Samagotchi::Steer.inject!(conversation, pending_input, iteration: 3, emit: ->(_) {}, cancel_controller: nil)
          in_turn << true
          release.pop
          conversation << { role: "model", content: "DONE" }
          Samagotchi::LLM::ModelResult.new(text: "DONE", conversation: conversation, exhausted: false, pending_tool_calls: false,
                                           tool_activity: [], canceled: false)
        end
        session.messages = earlier
        session.save(state_dir: tmpdir)
      end

      def on_disk = JSON.parse(File.read(Samagotchi::Session.session_file(session.id, state_dir: tmpdir)))

      def on_disk_messages = saved_messages(session.id, state_dir: tmpdir)

      it "keeps the turn so far on disk with an interrupted_turn mark, and the real messages once it ends" do
        start_worker(poll_interval: 5)
        enqueued_id = JSON.parse(post_turn("long task").body)["enqueued_id"]
        expect(pop!(in_turn, "the turn")).to be(true)

        # What a KILL now would leave: the prompt and both steps, marked.
        file = on_disk
        expect(file["status"]).to eq("running")
        expect(on_disk_messages.map { |m| m["content"] }.drop(1).grep_v(/\A\[SYSTEM: /))
          .to eq(["earlier", "ok", "long task", "", "[execute]\nstep1", "", "[execute]\nstep2"])
        expect(on_disk_messages[1]["display_refs"]).to eq([{ "kind" => "file" }])
        # It names the input the turn runs (ReplyWait.own_turn).
        expect(file["interrupted_turn"]).to include("iteration" => 3, "started_at" => a_kind_of(String), "at" => a_kind_of(String),
                                                    "enqueued_id" => enqueued_id)
        # The session in memory is untouched (the Bridge's snapshot shows
        # the turn in progress, not in the messages).
        expect(engine.session.messages.map { |m| m[:content] }).not_to include("long task")
        # Another save in the turn (a question asked: QuestionDesk) writes the checkpoint too.
        engine.session.save(state_dir: tmpdir)
        expect(on_disk["interrupted_turn"]).to include("iteration" => 3)
        expect(on_disk_messages.map { |m| m["content"] }).to include("[execute]\nstep2")

        release << true
        wait_for("the ended turn to be saved, idle") { on_disk["status"] == "idle" && on_disk_messages.last["content"] == "DONE" }
        expect(on_disk["interrupted_turn"]).to be_nil
        expect(engine.session.turn_checkpoint).to be_nil
      end

      it "saves the turn's metrics so far with the checkpoint (as a killed turn's), its own end's after" do
        start_worker(poll_interval: 5)
        post_turn("long task")
        expect(pop!(in_turn, "the turn")).to be(true)

        analytics = -> { JSON.parse(File.read(File.join(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), "analytics.json"))) }
        expect(analytics.call["turn_records"].map { |r| r.slice("status", "cancellation_reason") })
          .to eq([{ "status" => "canceled", "cancellation_reason" => "worker_stopped" }])

        release << true
        wait_for("the session to be saved idle") { on_disk["status"] == "idle" }
        wait_for("the completed turn's metrics") { analytics.call["turn_records"].map { |r| r["status"] } == ["completed"] }
      end

      it "writes at the first boundary, then when due, or at once for a merged line (its input file is gone)" do
        stub_const("Samagotchi::TurnCheckpoint::INTERVAL", 3600)
        @steer_at = 2
        start_worker(poll_interval: 5)
        post_turn("long task")
        expect(pop!(in_turn, "the turn")).to be(true)

        # Boundary 1 wrote (the prompt), boundary 2 merged a line (written
        # with it), boundary 3 was not due.
        contents = on_disk_messages.map { |m| m["content"] }
        expect(contents).to include("long task", "[execute]\nstep1", "steer me")
        expect(contents).not_to include("[execute]\nstep2")
        expect(on_disk["interrupted_turn"]).to include("iteration" => 2)

        release << true
        wait_for("the session to be saved idle") { on_disk["status"] == "idle" }
      end
    end

    # The race (docs/internals/block-renderers.md, A failed block is asked
    # for again): a fix asked as turn 1 ends, with prompt 2 queued, on a real
    # run_turn; the side request is held by its own gate.
    describe "a block fix racing the next turn" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:requests) { Queue.new }
      let(:in_turn) { Queue.new }
      let(:release) { Queue.new }
      let(:side_gate) { Queue.new }
      let(:fix_events) { Queue.new }
      let(:bad) { "graph TD\n  A--B\n" }
      let(:good) { "graph TD\n  A-->B" }
      let(:answer_one) { "One:\n\n```mermaid\n#{bad}```\n" }

      before do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        side = instance_double(Samagotchi::IdleClient)
        allow(side).to receive(:ask) do |_request, **|
          side_gate.pop
          Samagotchi::IdleClient::Summary.new(text: "```mermaid\n#{good}\n```", model: "m")
        end
        allow(Samagotchi::IdleClient).to receive(:for).and_return(side)
        # Turn 1 answers with the broken block at once; turn 2 waits to be
        # released. Each turn's request (its messages) is kept.
        allow(backend).to receive(:complete) do |messages:, **|
          requests << messages.map(&:dup)
          prompt = messages.last[:content]
          if prompt == "two"
            in_turn << true
            release.pop
          end
          text = prompt == "one" ? answer_one : "Two."
          Samagotchi::LLM::ModelResult.new(text: text, conversation: messages.map(&:dup) + [{ role: "model", content: text }],
                                           exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
        end
        # The page asks as turn 1's end event arrives, with prompt 2 queued.
        engine.subscribe(observer: lambda { |event|
          fix_events << event if event[:type] == :block_fix
          next unless event[:type] == :turn_completed && engine.session.messages.last[:content] == answer_one

          Samagotchi::SessionInbox.write_input(session_dir, prompt: "two", client_id: "web:x")
          @asked = engine.fix_block(turn_id: event[:turn_id], lang: "mermaid", source: bad, reason: "Parse error")
        })
      end

      def answer_in(messages) = messages.find { |m| m[:role] == "model" && m[:content].to_s.start_with?("One") }

      it "lands in the answer's text when it is back before the next turn starts: that turn sends the fix" do
        # The loop's step between the turns finds the result there.
        allow(engine).to receive(:apply_block_fixes).and_wrap_original do |original|
          if @asked && !@released
            @released = true
            side_gate << true
            eventually { expect(engine.block_fixes_running).to be_empty }
          end
          original.call
        end
        start_worker(poll_interval: 5)
        post_turn("one")
        pop!(requests, "turn 1's request")
        expect(pop!(in_turn, "turn 2")).to be(true)

        expect(@asked).to eq([202, { state: "running", key: Samagotchi::BlockFix.key("mermaid", bad) }])
        sent = answer_in(pop!(requests, "turn 2's request"))
        expect(sent[:content]).to eq("One:\n\n```mermaid\n#{good}\n```\n")
        expect(pop!(fix_events, "the fix's event")).to include(state: "fixed", landed: "answer")
        release << true
        wait_for("turn 2's end") { engine.session.messages.last[:content] == "Two." }
        expect(answer_in(engine.session.messages)[:content]).to include(good)
        expect(Samagotchi::BlockFix.stamps(answer_in(engine.session.messages))).to contain_exactly(include(state: "fixed"))
      end

      it "lands in the answer's display only when it is back after the next turn started: that turn sent the original" do
        start_worker(poll_interval: 5)
        post_turn("one")
        pop!(requests, "turn 1's request")
        expect(pop!(in_turn, "turn 2")).to be(true)
        sent = answer_in(pop!(requests, "turn 2's request"))
        expect(sent[:content]).to eq(answer_one)

        side_gate << true
        eventually { expect(engine.block_fixes_running).to be_empty }
        # Nothing is written while the turn runs.
        expect(answer_in(engine.session.messages)).not_to have_key(:display)
        release << true

        expect(pop!(fix_events, "the fix's event")).to include(state: "fixed", landed: "display")
        answer = answer_in(engine.session.messages)
        expect(answer[:content]).to eq(answer_one)
        expect(answer[:display]).to eq("One:\n\n```mermaid\n#{good}\n```\n")
        expect(engine.session.messages.last[:content]).to eq("Two.")
        saved = saved_messages(session.id, state_dir: tmpdir)
        wait_for("the display saved") do
          saved = saved_messages(session.id, state_dir: tmpdir)
          saved.any? { |m| m["display"].to_s.include?("A-->B") }
        end
        expect(saved.find { |m| m["display"] }["block_fixes"]).to contain_exactly(include("state" => "fixed"))
      end
    end

    describe "a chi scratch session" do
      before do
        session.scratch = true
        session.save(state_dir: tmpdir)
      end

      after { Array(@streams).each(&:close) }

      def follow(client_id: "tui:1")
        stream = Samagotchi::WorkerLink.client(session.id, session_dir: session_dir).follow(client_id: client_id) { |_| nil }
        (@streams ||= []) << stream
        stream
      end

      def open_streams = @worker.instance_variable_get(:@bridge).open_streams

      it "builds a scratch Engine" do
        start_worker(poll_interval: 0.05)

        expect(Samagotchi::Engine).to have_received(:new).with(hash_including(scratch: true))
      end

      it "stays up while its terminal's stream is open, and leaves once it has been closed for SCRATCH_GONE_AFTER (idle exit off), with no recap" do
        stub_const("Samagotchi::Worker::ScratchPart::SCRATCH_GONE_AFTER", 0.2)
        allow(engine).to receive(:write_recap_now)
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0)
        stream = follow
        wait_for("the terminal's stream") { open_streams == 1 }
        loop_rounds
        expect(@thread).to be_alive

        stream.close

        expect(join!(@thread, "the scratch worker").value).to eq(:scratch_left)
        expect(@worker.scratch?).to be(true)
        expect(engine).not_to have_received(:write_recap_now)
      end

      it "leaves once its terminal's stream has closed though a web tab's stream (a chi web proxy's, no client id) is still open" do
        stub_const("Samagotchi::Worker::ScratchPart::SCRATCH_GONE_AFTER", 0.2)
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0)
        terminal = follow
        follow(client_id: nil)
        wait_for("both streams") { open_streams == 2 }
        loop_rounds
        expect(@thread).to be_alive

        terminal.close

        expect(join!(@thread, "the scratch worker").value).to eq(:scratch_left)
      end

      it "cancels a turn running when its terminal has left for SCRATCH_GONE_AFTER (a question it waits on too), then leaves" do
        stub_const("Samagotchi::Worker::ScratchPart::SCRATCH_GONE_AFTER", 0.2)
        calls = []
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0)
        stream = follow
        wait_for("the terminal's stream") { open_streams == 1 }
        # A turn waiting on a question from here on (the join saw none).
        running = true
        # On the objects themselves: the Bridge's snapshot and the Engine's
        # read them too, so the question is one (#to_h).
        allow(engine.turn_state).to receive(:running?) { running }
        allow(engine.question_desk).to receive(:pending) { running ? Samagotchi::PendingQuestion.new(id: "q1") : nil }
        allow(engine.question_desk).to receive(:cancel) { |reason, **| calls << [:question, reason] }
        allow(engine.turn_state).to receive(:cancel!) do |reason, **|
          calls << [:turn, reason]
          running = false
        end
        loop_rounds
        expect(calls).to be_empty

        stream.close

        expect(join!(@thread, "the scratch worker").value).to eq(:scratch_left)
        expect(calls).to eq([[:question, "session_stopped"], %i[turn session_stopped]])
      end

      it "cancels nothing in a reconnect gap shorter than SCRATCH_GONE_AFTER (its terminal is still there)" do
        stub_const("Samagotchi::Worker::ScratchPart::SCRATCH_GONE_AFTER", 30)
        calls = []
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0)
        follow
        wait_for("the terminal's stream") { open_streams == 1 }
        allow(engine.turn_state).to receive(:running?).and_return(true)
        allow(engine.turn_state).to receive(:cancel!) { |reason, **| calls << reason }
        ticks = 0
        allow(@worker).to receive(:cancel_unattended_turn).and_wrap_original do |original|
          ticks += 1
          original.call
        end
        bridge = @worker.instance_variable_get(:@bridge)

        # The gap: no stream open for a few watch ticks, then the terminal's
        # reconnect is back.
        allow(bridge).to receive(:open_streams_of).and_return(0)
        wait_for("the scratch watch to tick in the gap") { ticks >= 3 }
        allow(bridge).to receive(:open_streams_of).and_call_original
        loop_rounds

        expect(calls).to be_empty
        expect(@thread).to be_alive
      end

      it "leaves when no terminal joined within the grace" do
        stub_const("Samagotchi::Worker::ScratchPart::SCRATCH_JOIN_GRACE", 0.1)
        start_worker(poll_interval: 0.05, idle_exit_minutes: 0)

        expect(join!(@thread, "the scratch worker").value).to eq(:scratch_left)
      end

      it "refuses a restart" do
        start_worker(poll_interval: 0.05)
        follow
        wait_for("the terminal's stream") { open_streams == 1 }

        port = JSON.parse(File.read(sidecar))["port"]
        res = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                             JSON.generate(client_id: "web:1", restart: true), "Content-Type" => "application/json",
                             **bridge_auth(sidecar))
        expect([res.code.to_i, JSON.parse(res.body)["reason"]]).to eq([409, "scratch"])
        loop_rounds
        expect(@thread).to be_alive
      end
    end

    describe "an exit request (POST /exit)" do
      def post_exit(client_id: "tui:1", stop: false)
        port = JSON.parse(File.read(sidecar))["port"]
        body = { client_id: client_id }
        body[:stop] = "all" if stop
        res = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                             JSON.generate(body), "Content-Type" => "application/json", **bridge_auth(sidecar))
        [res.code.to_i, JSON.parse(res.body)]
      end

      after { Array(@streams).each(&:close) }

      it "leaves at once when nothing keeps it, even with idle exit off, and the session isn't stopped" do
        start_worker(poll_interval: 5, idle_exit_minutes: 0)

        expect(post_exit.first).to eq(200)
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        expect(File.exist?(sidecar)).to be(false)
        expect(engine).to have_received(:stop_idle)
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).status).not_to eq(Samagotchi::Session::STATUS_STOPPED)
      end

      it "says the session is discarded when nothing happened in it, and leaves it for deleting" do
        allow(engine).to receive(:write_recap_now)
        start_worker(poll_interval: 5, idle_exit_minutes: 0)

        expect(post_exit.last).to include("discard" => true)
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        expect(@worker.discard?).to be(true)
        expect(engine).not_to have_received(:write_recap_now)
      end

      it "writes a recap as it leaves, after closing the Bridge and stopping the idle jobs" do
        session.model_name = "Qwen3-14B"
        session.save(state_dir: tmpdir)
        order = []
        allow(engine).to receive(:stop_idle) { order << :stop_idle }
        allow(engine).to receive(:write_recap_now) { order << [:recap, File.exist?(sidecar)] }
        start_worker(poll_interval: 5, idle_exit_minutes: 0)

        expect(post_exit.first).to eq(200)
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        expect(order).to eq([:stop_idle, [:recap, false]])
      end

      it "writes no recap for an exit that deletes the session (/exit --delete)" do
        session.model_name = "Qwen3-14B"
        session.save(state_dir: tmpdir)
        allow(engine).to receive(:write_recap_now)
        start_worker(poll_interval: 5, idle_exit_minutes: 0)
        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                       JSON.generate(client_id: "tui:1", delete: true), "Content-Type" => "application/json", **bridge_auth(sidecar))

        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        expect(engine).not_to have_received(:write_recap_now)
      end

      it "says it keeps a session on another model" do
        session.model_name = "Qwen3-14B"
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5, idle_exit_minutes: 0)

        expect(post_exit.last).to include("discard" => false)
        join!(@thread, "the worker")
        expect(@worker.discard?).to be(false)
      end

      it "stays up while a turn runs" do
        start_worker(poll_interval: 0.05)
        allow(engine.turn_state).to receive(:running?).and_return(true)

        expect(post_exit).to eq([409, { "status" => "held", "reason" => "turn_running", "session_id" => session.id }])
        loop_rounds
        expect(@thread).to be_alive
      end

      def follow(client_id: nil)
        stream = Samagotchi::WorkerLink.client(session.id, session_dir: session_dir).follow(client_id: client_id) { |_| nil }
        (@streams ||= []) << stream
        stream
      end

      def open_streams = @worker.instance_variable_get(:@bridge).open_streams

      it "leaves while the asker's own stream is open" do
        start_worker(poll_interval: 0.05)
        follow(client_id: "tui:1")
        wait_for("the asker's stream") { open_streams == 1 }

        expect(post_exit.first).to eq(200)
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
      end

      it "stays up while another client holds a stream" do
        start_worker(poll_interval: 0.05)
        follow(client_id: "tui:1")
        follow # a web tab
        wait_for("both streams") { open_streams == 2 }

        expect(post_exit.last).to include("reason" => "client_connected")
        loop_rounds
        expect(@thread).to be_alive
      end

      def child(id, state: "running")
        Samagotchi::ChildrenStatus::Child.new(id: id, short_id: id[0, 8], title: "Fix the composer", state: state,
                                              waiting: nil, live: true, delegate: true, cwd: tmpdir, branch: nil,
                                              last_reply: nil, last_reply_at: nil, reported: false,
                                              updated_at: Time.now.iso8601, archived: false)
      end

      describe "the exit ask" do
        def child_stub(stopped)
          allow(Samagotchi::ChildrenStatus).to receive(:of).and_return([child("c1c1c1c1-1111")])
          allow(Samagotchi::SessionManager).to receive(:stop_session) { |id, **| stopped << id }
        end

        it "lists what the user can stop when only that holds the worker, and stays up" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          child_stub([])
          start_worker(poll_interval: 0.05)

          status, body = post_exit

          expect(status).to eq(409)
          expect(body["reason"]).to eq("reminders")
          expect(body["holds"]).to eq([{ "kind" => "reminders",
                                         "items" => [{ "id" => "api_health", "label" => "api_health",
                                                       "detail" => "every 20m" }] },
                                       { "kind" => "delegates",
                                         "items" => [{ "id" => "c1c1c1c1-1111", "label" => "Fix the composer",
                                                       "detail" => "running a turn" }] }])
          loop_rounds
          expect(@thread).to be_alive
        end

        it "stops them all and leaves when the body says so, reporting what it stopped" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          stopped = []
          child_stub(stopped)
          start_worker(poll_interval: 0.05)

          status, body = post_exit(stop: true)

          expect(status).to eq(200)
          expect(body["stopped"]).to eq({ "reminders" => ["api_health"], "tasks" => [],
                                          "delegates" => ["c1c1c1c1"] })
          expect(stopped).to eq(["c1c1c1c1-1111"])
          expect(engine.reminder_store.reminders).to be_empty
          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
          expect(File.exist?(File.join(session_dir, Samagotchi::ReminderCarry::FILE))).to be(false)
        end

        it "refuses the stop-all when something the user can't stop appeared meanwhile" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          start_worker(poll_interval: 0.05)
          allow(engine.turn_state).to receive(:running?).and_return(true)

          status, body = post_exit(stop: true)

          expect(status).to eq(409)
          expect(body["reason"]).to eq("turn_running")
          expect(body).not_to include("holds")
          loop_rounds
          expect(@thread).to be_alive
        end

        it "asks when a delegate running is all that is left, and stops it on the answer" do
          stopped = []
          allow(Samagotchi::ChildrenStatus).to receive(:of).and_return([child("c1c1c1c1-1111")])
          allow(Samagotchi::SessionManager).to receive(:stop_session) { |id, **| stopped << id }
          start_worker(poll_interval: 0.05)

          status, body = post_exit

          expect(status).to eq(409)
          expect(body["reason"]).to eq("delegates")
          expect(body["holds"]).to eq([{ "kind" => "delegates",
                                         "items" => [{ "id" => "c1c1c1c1-1111", "label" => "Fix the composer",
                                                       "detail" => "running a turn" }] }])
          loop_rounds
          expect(@thread).to be_alive

          status, body = post_exit(stop: true)

          expect(status).to eq(200)
          expect(body["stopped"]).to eq({ "reminders" => [], "tasks" => [], "delegates" => ["c1c1c1c1"] })
          expect(stopped).to eq(["c1c1c1c1-1111"])
          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        end

        it "does not ask for a delete exit: a delegate alone leaves, as before" do
          allow(Samagotchi::ChildrenStatus).to receive(:of).and_return([child("c1c1c1c1-1111")])
          start_worker(poll_interval: 0.05)
          port = JSON.parse(File.read(sidecar))["port"]
          res = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                               JSON.generate(client_id: "tui:1", delete: true), "Content-Type" => "application/json", **bridge_auth(sidecar))

          expect(res.code.to_i).to eq(200)
          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        end
      end

      describe "with restart: true" do
        def post_restart
          port = JSON.parse(File.read(sidecar))["port"]
          res = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                               JSON.generate(client_id: "web:1", restart: true), "Content-Type" => "application/json", **bridge_auth(sidecar))
          [res.code.to_i, JSON.parse(res.body)]
        end

        it "leaves as :restart while other clients' streams are open, keeping even an empty session, with no recap" do
          allow(engine).to receive(:write_recap_now)
          start_worker(poll_interval: 0.05)
          follow(client_id: "tui:1")
          follow # a web tab
          wait_for("both streams") { open_streams == 2 }

          expect(post_restart).to eq([200, { "status" => "restarting", "session_id" => session.id }])
          expect(join!(@thread, "the worker").value).to eq(:restart)
          expect(@worker.discard?).to be(false)
          expect(engine).not_to have_received(:write_recap_now)
        end

        def carry_file = File.join(session_dir, Samagotchi::ReminderCarry::FILE)

        it "carries its reminders to the next worker: written as it leaves, restored and deleted as that one starts" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          id = engine.reminder_store.reminders["api_health"][:id]
          start_worker(poll_interval: 0.05)

          expect(post_restart.first).to eq(200)
          expect(join!(@thread, "the worker").value).to eq(:restart)
          carried = JSON.parse(File.read(carry_file))
          expect(carried).to include("session_id" => session.id)
          expect(carried["reminders"].map { |r| r.slice("id", "name", "interval_minutes") })
            .to eq([{ "id" => id, "name" => "api_health", "interval_minutes" => 20 }])

          allow(Samagotchi::Engine).to receive(:new).and_call_original
          successor = Samagotchi::Engine.new(client: test_client)
          allow(successor).to receive(:start_idle)
          allow(successor).to receive(:stop_idle)
          allow(Samagotchi::Engine).to receive(:new).and_return(successor)
          start_worker(poll_interval: 0.05)

          wait_for("the successor's reminders") { successor.reminder_store.any? }
          expect(successor.reminder_store.reminders["api_health"]).to include(id: id, interval_minutes: 20,
                                                                              description: "check the API")
          expect(File.exist?(carry_file)).to be(false)
        end

        it "writes no hand-off when a stop lands between the request and the leave" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          start_worker(poll_interval: 0.05)
          policy = @worker.instance_variable_get(:@idle_exit)
          looks = 0
          allow(policy).to receive(:hold_for_restart) do
            looks += 1
            # The leave's look, under the lock: the stop's marker is down by now.
            Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir) if looks == 2
            nil
          end

          expect(post_restart.first).to eq(200)
          expect(join!(@thread, "the worker").value).to eq(:restart)
          expect(File.exist?(carry_file)).to be(false)
        end

        it "takes a later exit request as the one already leaving, so a stop-all can't undo the restart" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          start_worker(poll_interval: 0.05)
          policy = @worker.instance_variable_get(:@idle_exit)
          worker = @worker
          looks = 0
          later = nil
          allow(policy).to receive(:hold_for_restart) do
            looks += 1
            # A stop-all that came in after the restart was taken, before the leave.
            later = worker.send(:exit_request, "tui:1", stop: true) if looks == 2
            nil
          end

          expect(post_restart.first).to eq(200)
          expect(join!(@thread, "the worker").value).to eq(:restart)
          # Refused (the Bridge's 409), not told it will exit.
          expect(later).to eq(Samagotchi::WorkerIdleExit.leaving(:restart))
          expect(engine.reminder_store.reminders.keys).to eq(["api_health"])
          expect(JSON.parse(File.read(carry_file))["reminders"].map { |r| r["name"] }).to eq(["api_health"])
        end

        it "stays up with its reminders when the hand-off can't be written" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          allow(Samagotchi::ReminderCarry).to receive(:write).and_raise(Errno::ENOSPC)
          start_worker(poll_interval: 0.05)

          expect(post_restart.first).to eq(200)
          loop_rounds
          expect(@thread).to be_alive
          expect(engine.reminder_store.reminders.keys).to eq(["api_health"])
        end

        # The failed hand-off lets the restart's claim go: a later exit of
        # another kind is taken, not refused as "restarting".
        it "takes a later stop-all exit once the restart's hand-off failed" do
          engine.reminder_store.register(name: "api_health", description: "check the API", interval_minutes: 20)
          allow(Samagotchi::ReminderCarry).to receive(:write).and_raise(Errno::ENOSPC)
          start_worker(poll_interval: 0.05)

          expect(post_restart.first).to eq(200)
          loop_rounds
          expect(@thread).to be_alive
          status, body = post_exit(stop: true)

          expect(status).to eq(200)
          expect(body["stopped"]).to include("reminders" => ["api_health"])
          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
        end

        it "restores nothing into a stopped session's worker, and deletes the hand-off" do
          File.write(carry_file, JSON.generate("session_id" => session.id, "written_at" => Time.now.utc.iso8601(3),
                                               "reminders" => [{ "id" => "a1", "name" => "late", "description" => "d",
                                                                 "interval_minutes" => 5,
                                                                 "next_fire_at" => Time.now.utc.iso8601(3) }]))
          Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          hold_worker(session_dir)
          worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                       idle_exit_minutes: 0, poll_interval: 0.05)
          @thread = Thread.new { worker.run }

          expect(join!(@thread, "the worker").value).to eq(:stopped)
          expect(File.exist?(carry_file)).to be(false)
          expect(engine.reminder_store.any?).to be(false)
        end

        it "restores nothing from another session's hand-off, or one too old, and deletes it" do
          [{ "session_id" => "99999999-2222-3333-4444-555555555555", "written_at" => Time.now.utc.iso8601(3) },
           { "session_id" => session.id, "written_at" => (Time.now - 3600).utc.iso8601(3) }].each do |head|
            File.write(carry_file, JSON.generate(head.merge("reminders" => [
              { "id" => "a1", "name" => "stale", "description" => "d", "interval_minutes" => 5,
                "next_fire_at" => Time.now.utc.iso8601(3) }
            ])))
            start_worker(poll_interval: 0.05)
            expect(File.exist?(carry_file)).to be(false)
            expect(engine.reminder_store.any?).to be(false)
            expect(post_restart.first).to eq(200)
            join!(@thread, "the worker")
          end
        end

        it "stays up while a question waits, and checks again as it leaves" do
          start_worker(poll_interval: 0.05)
          allow(engine.question_desk).to receive(:pending).and_return({ id: "q1" })
          expect(post_restart.last).to include("status" => "held", "reason" => "question_pending")
          loop_rounds
          expect(@thread).to be_alive

          allow(engine.question_desk).to receive(:pending).and_return(nil)
          policy = @worker.instance_variable_get(:@idle_exit)
          allow(policy).to receive(:hold_for_restart).and_return(nil, :input_queued)
          expect(post_restart.first).to eq(200)
          loop_rounds
          expect(@thread).to be_alive # held at the second look, as it left
        end
      end

      it "claims an exit before its stop-all: a restart asked meanwhile is refused, and the worker leaves as the exit" do
        start_worker(poll_interval: 0.05)
        worker = @worker
        policy = worker.instance_variable_get(:@idle_exit)
        ask = Samagotchi::WorkerIdleExit::Hold.new(
          reason: :reminders, holds: [Samagotchi::WorkerIdleExit::StoppableHold.new(kind: :reminders, items: [])]
        )
        looks = 0
        allow(policy).to receive(:request_hold).and_wrap_original do |original, **kw|
          looks += 1
          looks == 1 ? ask : original.call(**kw)
        end
        entered = Queue.new
        release = Queue.new
        allow(worker.hold_stop).to receive(:stop_all) do
          entered << true
          release.pop
          Samagotchi::HoldStop::Stopped.new(reminders: [], tasks: [], delegates: [])
        end

        plain = Thread.new { worker.send(:exit_request, "tui:1", stop: true) }
        pop!(entered, "the plain exit's stop-all")
        expect(worker.send(:exit_request, "web:1", restart: true)).to eq(Samagotchi::WorkerIdleExit.leaving(:exit))
        release << true

        expect(join!(plain, "the plain exit").value).to be_nil
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
      end

      it "takes a second exit of the kind already taken as accepted" do
        start_worker(poll_interval: 0.05)
        worker = @worker
        leaving = Queue.new
        release = Queue.new
        allow(worker).to receive(:leave_on_request).and_wrap_original do |original|
          leaving << true
          release.pop
          original.call
        end

        expect(worker.send(:exit_request, "tui:1")).to be_nil
        pop!(leaving, "the leave")
        expect(worker.send(:exit_request, "tui:2")).to be_nil
        expect(worker.send(:exit_request, "web:1", delete: true)).to eq(Samagotchi::WorkerIdleExit.leaving(:exit))
        release << true
        expect(join!(@thread, "the worker").value).to eq(:exit_requested)
      end

      it "answers :starting before the idle-exit policy exists" do
        worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir)
        expect(worker.send(:exit_request, "tui:1")).to eq(Samagotchi::WorkerIdleExit::Hold.new(reason: :starting))
      end
    end

    describe "a failed turn" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:events) { Queue.new }
      let(:earlier) { [{ role: "system", content: "sys" }, { role: "user", content: "earlier" }, { role: "model", content: "ok" }] }

      before do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        # The Engine keeps the failed prompt in the session (and saves it);
        # the worker must take it out again.
        allow(backend).to receive(:complete) do |messages:, **|
          prompt = messages.last[:content]
          turns << [prompt, mono]
          SpecWaiting.pop!(@boom_gate, "the example to queue the next prompt", timeout: 30) if @boom_gate && prompt == "boom"
          if %w[steps overflow].include?(prompt)
            # Two tool steps, then the host refuses the next request (402,
            # or a 400 context overflow).
            steps = [{ role: "model", content: "", tool_calls: [{ id: "c1", name: "execute", arguments: {} }] },
                     { role: "tool_response", content: "[execute]\nstep1", tool_call_id: "c1" },
                     { role: "model", content: "", tool_calls: [{ id: "c2", name: "execute", arguments: {} }] },
                     { role: "tool_response", content: "[execute]\nstep2", tool_call_id: "c2" }]
            error = if prompt == "overflow"
                      Samagotchi::LLM::BadRequest.new("main: HTTP 400: exceeds the context", host: "main", status: 400,
                                                                                             context_overflow: true)
                    else
                      Samagotchi::LLM::OutOfCredits.new("main: HTTP 402: Insufficient credits", host: "main", status: 402)
                    end
            raise Samagotchi::LLM::FailedTurn.attach(error, messages.map(&:dup) + steps)
          end
          raise Samagotchi::LLM::ServerError.new("main: HTTP 500: boom", host: "main", status: 500) unless prompt == "fine"

          Samagotchi::LLM::ModelResult.new(text: "FINE", conversation: messages + [{ role: "model", content: "FINE" }],
                                           exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
        end
        session.messages = earlier
        session.save(state_dir: tmpdir)
        engine.subscribe(observer: ->(event) { events << event })
      end

      def drain_events
        list = []
        list << events.pop until events.empty?
        list
      end

      def saved_messages
        Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.map { |m| m[:content] }
      end

      def conversation = engine.messages_checkpoint.map { |m| m[:content] }

      it "keeps the worker up, puts the conversation back and gives the prompt back to its sender" do
        start_worker(poll_interval: 5)

        post_turn("boom")
        expect(next_turn&.first).to eq("boom")
        seen = []
        wait_for("the prompt_restored event") { (seen += drain_events).any? { |e| e[:type] == :prompt_restored } }

        types = seen.map { |e| e[:type] }
        expect(types.index(:turn_failed)).to be < types.index(:prompt_restored)
        restored = seen.find { |e| e[:type] == :prompt_restored }
        expect(restored).to include(prompt: "boom")
        expect(restored[:origin]).to include(:enqueued_id)
        expect(conversation.first(3)).to eq(%w[sys earlier ok])
        expect(conversation.last).to include("failed before any answer").and include("went back to the user")
        expect(conversation.length).to eq(4)
        wait_for("the failed prompt taken out of the session") { saved_messages.first(3) == %w[sys earlier ok] && saved_messages.length == 4 }
        expect(@thread).to be_alive

        post_turn("fine")
        expect(next_turn&.first).to eq("fine")
        wait_for("the fine turn to be saved") { saved_messages.drop(1).grep_v(/\A\[SYSTEM: /) == %w[earlier ok fine FINE] }
        expect(saved_messages[3]).to start_with("[SYSTEM: the previous turn failed")
      end

      it "keeps a turn that failed after tool steps: saved with its steps, no prompt handed back, !rollback still erases it" do
        start_worker(poll_interval: 5)

        post_turn("steps")
        expect(next_turn&.first).to eq("steps")
        seen = []
        wait_for("the turn_failed event") { (seen += drain_events).any? { |e| e[:type] == :turn_failed } }
        expect(seen.find { |e| e[:type] == :turn_failed }).to include(error_kind: :credits, kept_steps: 2)
        # The system head is the Engine's own prompt now (the turn's).
        kept = ["earlier", "ok", "steps", "", "[execute]\nstep1", "", "[execute]\nstep2"]
        wait_for("the failed turn's steps kept") { saved_messages.drop(1).first(7) == kept && saved_messages.length == 9 }
        expect(saved_messages.last).to eq("[SYSTEM: the previous turn failed after 2 tool steps: out of credits on host main: " \
                                          "HTTP 402: Insufficient credits; add credits, then send again. Its work so far " \
                                          "(tool calls, file changes) stays; the user's last message is not answered yet.]")
        expect(conversation.length).to eq(9)
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).last_turn.to_file).to include("outcome" => "failed", "kept_steps" => 2)
        expect(@thread).to be_alive

        # The next prompt continues from the kept steps.
        post_turn("fine")
        expect(next_turn&.first).to eq("fine")
        wait_for("the fine turn to be saved") { saved_messages.last == "FINE" }
        expect(saved_messages.drop(1).grep_v(/\A\[SYSTEM: /)).to eq(kept + %w[fine FINE])
        expect(seen + drain_events).to(satisfy { |events| events.none? { |e| e[:type] == :prompt_restored } })
      end

      it "rolls back a context overflow after tool steps and gives its prompt back, as before" do
        start_worker(poll_interval: 5)

        post_turn("overflow")
        expect(next_turn&.first).to eq("overflow")
        seen = []
        wait_for("the prompt_restored event") { (seen += drain_events).any? { |e| e[:type] == :prompt_restored } }
        expect(seen.find { |e| e[:type] == :turn_failed }).not_to have_key(:kept_steps)
        expect(seen.find { |e| e[:type] == :prompt_restored }).to include(prompt: "overflow")
        wait_for("the failed prompt taken out of the session") { saved_messages.first(3) == %w[sys earlier ok] && saved_messages.length == 4 }
        expect(saved_messages.last).to include("failed after 2 tool steps: the conversation is too long")
          .and include("went back to the user")
      end

      it "lets !rollback erase a kept failed turn" do
        start_worker(poll_interval: 5)

        post_turn("steps")
        wait_for("the failed turn's steps kept") { saved_messages.length == 9 }
        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command"),
                       JSON.generate(line: "!rollback", client_id: "web:1"), "Content-Type" => "application/json", **bridge_auth(sidecar))

        eventually { expect(saved_messages.drop(1)).to eq(%w[earlier ok]) }
      end

      it "rolls back with the event log held, so a snapshot sees the failed turn or its restore, not half of it" do
        held = []
        allow(engine).to receive(:rollback_to).and_wrap_original do |original, checkpoint|
          held << engine.event_log.held?
          original.call(checkpoint)
        end
        start_worker(poll_interval: 5)

        post_turn("boom")

        wait_for("the checkpoint's save") { held.any? }
        expect(held).to eq([true])
      end

      it "runs a prompt queued behind the failed one" do
        @boom_gate = Queue.new
        start_worker(poll_interval: 5)

        post_turn("boom")
        expect(next_turn&.first).to eq("boom")
        post_turn("fine")
        @boom_gate << true

        expect(next_turn&.first).to eq("fine")
        wait_for("the queued fine turn to be saved") { saved_messages.drop(1).grep_v(/\A\[SYSTEM: /) == %w[earlier ok fine FINE] }
      end

      it "survives a failed initial prompt too" do
        session.messages = []
        session.last_prompt = "boom"
        session.save(state_dir: tmpdir)

        start_worker(poll_interval: 5)

        expect(next_turn&.first).to eq("boom")
        seen = []
        wait_for("the prompt_restored event") { (seen += drain_events).any? { |e| e[:type] == :prompt_restored } }
        expect(seen.find { |e| e[:type] == :prompt_restored }).to include(prompt: "boom", origin: { client_id: Samagotchi::ClientId::FIRST_PROMPT })
        expect(@thread).to be_alive
        wait_for("the failed initial prompt's note") { saved_messages.length == 1 && saved_messages.first.start_with?("[SYSTEM: the previous turn failed") }
      end
    end

    describe "a session file's parent_answers that isn't a level" do
      let(:seen) { [] }

      before { engine.subscribe(observer: ->(event) { seen << event }) }

      def warnings = seen.select { |e| e[:type] == :guardrail_warning && e[:label] == "parent_answers" }

      it "warns once as the worker loads it: hard applies" do
        session.parent_answers = "sofft"
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5)

        expect(warnings.map { |e| e[:message] })
          .to eq(["parent_answers \"sofft\" in session #{session.id} isn't hard/standard/soft; hard applies"])
        post_turn("hello")
        wait_for("a turn") { !turns.empty? }
        expect(warnings.size).to eq(1)
      end

      it "says nothing for a level or none" do
        session.parent_answers = "soft"
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5)

        expect(warnings).to be_empty
      end
    end

    describe "a turn that runs out of iterations" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:events) { Queue.new }
      let(:seen) { [] }

      before do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        allow(backend).to receive(:complete) do |messages:, **|
          prompt = messages.last[:content]
          turns << [prompt, mono]
          if prompt == "long task"
            Samagotchi::LLM::ModelResult.new(
              text: "", conversation: messages + [{ role: "model", content: "calling ls" }, { role: "tool_response", content: "a b" }],
              exhausted: true, pending_tool_calls: true, canceled: false,
              tool_activity: [{ tool: "execute", status: "ok", params: 'command="ls"' }]
            )
          else
            Samagotchi::LLM::ModelResult.new(text: "OK", conversation: messages + [{ role: "model", content: "OK" }],
                                             exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
          end
        end
        engine.subscribe(observer: ->(event) { events << event })
      end

      def saw?(type)
        seen << events.pop until events.empty?
        seen.any? { |e| e[:type] == type }
      end

      def saved_messages
        Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.drop(1).map { |m| m[:content] }
      end

      def bridge_snapshot
        port = JSON.parse(File.read(sidecar))["port"]
        JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{port}/session/#{session.id}/snapshot"), bridge_auth(sidecar)))["snapshot"]
      end

      it "offers to continue it, from its tool results (no [No response] placeholder)" do
        start_worker(poll_interval: 5)

        post_turn("long task")

        wait_for("the continue offer") { saw?(:continue_offered) }
        offered = seen.find { |e| e[:type] == :continue_offered }
        expect(offered[:context]).to eq(original_prompt: "long task", tool_trace: ['execute status=ok params=command="ls"'],
                                        last_model_intent: "calling ls")
        expect(offered[:no_interrupt]).to be(false)
        expect(bridge_snapshot["continue_offer"]).to include("context" => include("original_prompt" => "long task"))
        wait_for("the turn to be saved") { saved_messages == ["long task", "calling ls", "a b"] }
      end

      it "holds a parent agent's /more yes (cli:answer) to guardrails.parent_answers: hard refuses it, a person's goes" do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return("hard")
        start_worker(poll_interval: 5)
        post_turn("long task")
        wait_for("the continue offer") { saw?(:continue_offered) }

        port = JSON.parse(File.read(sidecar))["port"]
        post = lambda do |client_id|
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command"),
                         JSON.generate(line: "/more yes", client_id: client_id), "Content-Type" => "application/json", **bridge_auth(sidecar))
        end
        post.call("cli:answer")
        wait_for("the /more command to run") { seen.any? { |e| e[:type] == :command_ran } if saw?(:command_ran) }
        ran = seen.find { |e| e[:type] == :command_ran }
        expect(ran).to include(status: "error")
        expect(ran[:output]).to include("a parent agent may only stop this turn here (guardrails.parent_answers: hard)")
        expect(saw?(:continue_resolved)).to be(false)
        expect(bridge_snapshot["continue_offer"]).not_to be_nil

        post.call("web:1")
        wait_for("the continue_resolved event") { saw?(:continue_resolved) }
        expect(seen.find { |e| e[:type] == :continue_resolved }).to include(decision: "resume", client_id: "web:1")
      end

      # A TUI's or the web's answer names no sender (only chi answer's
      # does): the owner's card answer (ClientId::CARD_ANSWER), so a
      # person's Continue un-archives the session and resets the wakes.
      it "takes a TUI or web Continue tap (no client id) as the owner's: un-archives and resets the wakes" do
        start_worker(poll_interval: 5)
        post_turn("long task")
        wait_for("the continue offer") { saw?(:continue_offered) && saw?(:question_requested) }
        Samagotchi::ArchiveStore.archive(session.id, state_dir: tmpdir)
        wakes = @worker.instance_variable_get(:@wakes)
        resets = Queue.new
        allow(wakes).to receive(:human_input!).and_wrap_original do |original, **kwargs|
          original.call(**kwargs).tap { resets << kwargs }
        end
        question = seen.reverse.find { |e| e[:type] == :question_requested }[:pending_question]

        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/answer"),
                       JSON.generate(id: question[:id], selected: [Samagotchi::ContinueOffer::CONTINUE]),
                       "Content-Type" => "application/json", **bridge_auth(sidecar))

        wait_for("the continue_resolved event") { saw?(:continue_resolved) }
        expect(seen.find { |e| e[:type] == :continue_resolved }).to include(decision: "resume",
                                                                            client_id: Samagotchi::ClientId::CARD_ANSWER)
        expect(pop!(resets, "the wakes' reset")).to eq(interactive: false)
        expect(Samagotchi::ArchiveStore.archived?(session_dir)).to be(false)
      end

      it "drops the offer when a new prompt is taken, keeping the partial turn (D2)" do
        start_worker(poll_interval: 5)
        post_turn("long task")
        wait_for("the continue offer") { saw?(:continue_offered) }

        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                       JSON.generate(session_id: session.id, prompt: "something else", client_id: "web:1"),
                       "Content-Type" => "application/json", **bridge_auth(sidecar))

        wait_for("the second turn to complete") { saw?(:turn_completed) && seen.count { |e| e[:type] == :turn_completed } == 2 }
        types = seen.map { |e| e[:type] }
        resolved = seen.find { |e| e[:type] == :continue_resolved }
        expect(resolved).to include(decision: "dropped", client_id: "web:1")
        expect(types.index(:continue_resolved)).to be < types.rindex(:turn_started)
        expect(bridge_snapshot["continue_offer"]).to be_nil
        wait_for("the continued turn to be saved") { saved_messages == ["long task", "calling ls", "a b", "something else", "OK"] }
      end

      it "drops the offer when a reminder turn runs, so a later no can't roll the reminder's exchange back" do
        start_worker(poll_interval: 5)
        post_turn("long task")
        wait_for("the continue offer") { saw?(:continue_offered) }

        allow(engine).to receive(:reminders_due?).and_return(true)
        @reminder_callback.call(["stretch"])

        wait_for("the second turn to complete") { seen.count { |e| e[:type] == :turn_completed } == 2 if saw?(:turn_completed) }
        types = seen.map { |e| e[:type] }
        expect(seen.find { |e| e[:type] == :continue_resolved }).to include(decision: "dropped", client_id: "system:reminder")
        expect(types.index(:continue_resolved)).to be < types.rindex(:turn_started)
        expect(bridge_snapshot["continue_offer"]).to be_nil
        expect(@worker.instance_variable_get(:@turn_flow).awaiting_continue?).to be(false)
        # A !rollback sent the moment the reminder's turn_completed arrives,
        # as a UI would: the worker runs it on its loop, after the reminder
        # turn closed the rollback window (calling TurnFlow#rollback! from
        # here raced that close).
        port = JSON.parse(File.read(sidecar))["port"]
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command"),
                       JSON.generate(line: "!rollback", client_id: "web:1"), "Content-Type" => "application/json", **bridge_auth(sidecar))
        wait_for("the command to run") { saw?(:command_ran) }
        expect(seen.find { |e| e[:type] == :command_ran }).to include(line: "!rollback", output: "nothing to rollback")
      end
    end

    describe "commands (POST /session/:id/command)" do
      let(:backend) { test_backend.tap { |stub| run_on(engine, stub) } }
      let(:events) { Queue.new }
      let(:seen) { [] }
      let(:release) { Queue.new }

      before do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        allow(engine).to receive(:run_turn).and_call_original
        allow(backend).to receive(:complete) do |messages:, **kwargs|
          prompt = messages.last[:role] == "user" ? messages.last[:content] : :continue
          turns << [prompt, mono, kwargs]
          case prompt
          when "slow"
            release.pop
            kwargs[:pending_input]&.call # an iteration boundary
          when "slow, no boundary", "slow, then canceled"
            release.pop
          end
          if prompt == "long task"
            Samagotchi::LLM::ModelResult.new(text: "", conversation: messages + [{ role: "tool_response", content: "r1" }],
                                             exhausted: true, pending_tool_calls: true, tool_activity: [], canceled: false)
          elsif ["cancel me", "slow, then canceled"].include?(prompt)
            Samagotchi::LLM::ModelResult.new(text: "", conversation: messages + [{ role: "model", content: "Partial\n[interrupted]" }],
                                             exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: true,
                                             cancellation_reason: :manual)
          else
            Samagotchi::LLM::ModelResult.new(text: "OK", conversation: messages + [{ role: "model", content: "OK" }],
                                             exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
          end
        end
        engine.subscribe(observer: ->(event) { events << event })
      end

      def port = JSON.parse(File.read(sidecar))["port"]

      def post_command(line, client_id: "tui:9", session_id: session.id, card: nil, enqueued_id: nil)
        body = { line: line, client_id: client_id, enqueued_id: enqueued_id }.compact
        body[:card] = card unless card.nil?
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session_id}/command"),
                       JSON.generate(body), "Content-Type" => "application/json", **bridge_auth(sidecar))
      end

      def events_seen
        seen << events.pop until events.empty?
        seen
      end

      def ran(command_id, timeout: 5)
        wait_for("command #{command_id} to run", timeout: timeout) do
          events_seen.any? { |e| e[:type] == :command_ran && e[:command_id] == command_id }
        end
        seen.find { |e| e[:type] == :command_ran && e[:command_id] == command_id }
      end

      def saved_messages
        Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.drop(1).map { |m| m[:content] }
      end

      it "runs a command on the worker and tells every UI: command_queued at once, then command_ran" do
        start_worker(poll_interval: 5)

        reply = post_command("/model")

        expect(reply.code).to eq("202")
        command_id = JSON.parse(reply.body)["command_id"]
        done = ran(command_id)
        expect(done).to include(client_id: "tui:9", line: "/model", status: "ok", changed: [], model_name: "Gemma-4B-it",
                                output: "runtime model: Gemma-4B-it (profile=gemma4, name)")
        # Only a served model (main:served) names the id it runs on.
        expect(done).not_to have_key(:model_served)
        queued = seen.find { |e| e[:type] == :command_queued }
        expect(queued).to include(command_id: command_id, client_id: "tui:9", line: "/model")
        expect(queued[:event_seq]).to be < done[:event_seq]
      end

      # P3: tightening from anyone; loosening only from a user at a UI (a
      # web tab, a chi TUI), never chi send, chi answer's marker, a
      # delegate's follow-up, a plugin or an unmarked input.
      it "lets only a user at a UI loosen /parent-answers; anyone tightens; the session file keeps it" do
        session.parent_answers = "hard"
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5)
        stored = -> { Samagotchi::Session.load(session.id, state_dir: tmpdir).parent_answers }

        ["cli:send", "cli:answer", Samagotchi::ClientId::CARD_ANSWER].each do |client_id|
          done = ran(JSON.parse(post_command("/parent-answers soft", client_id: client_id).body)["command_id"])
          expect(done).to include(status: "error"), client_id.inspect
          expect(done[:output]).to include("loosening parent_answers is the user's"), client_id.inspect
        end
        # An unmarked command isn't run at all (every sender names itself),
        # nor one from a sender that may not send commands.
        expect(post_command("/parent-answers soft", client_id: nil).code).to eq("400")
        expect(%w[delegate:abcd1234 plugin].map { |id| post_command("/parent-answers soft", client_id: id).code }).to eq(%w[403 403])
        # The same line as a message (chi send -m, /queue TEXT): the Bridge runs it as the command, with its client.
        Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                       JSON.generate(session_id: session.id, prompt: "/parent-answers soft", client_id: "cli:answer"),
                       "Content-Type" => "application/json", **bridge_auth(sidecar))
        wait_for("the fourth command_ran") { events_seen.count { |e| e[:type] == :command_ran } >= 4 }
        expect(seen.select { |e| e[:type] == :command_ran }.last).to include(status: "error")
        expect(stored.call).to eq("hard")

        done = ran(JSON.parse(post_command("/parent-answers standard", client_id: "web:1").body)["command_id"])
        expect(done).to include(status: "ok", changed: ["parent_answers"])
        wait_for("parent_answers standard to be saved") { stored.call == "standard" }
        done = ran(JSON.parse(post_command("/parent-answers hard", client_id: "cli:send").body)["command_id"])
        expect(done).to include(status: "ok", changed: ["parent_answers"])
        wait_for("parent_answers hard to be saved") { stored.call == "hard" }
        done = ran(JSON.parse(post_command("/parent-answers default", client_id: "tui:9").body)["command_id"])
        expect(done).to include(status: "ok")
        wait_for("parent_answers to be cleared") { stored.call.nil? }
      end

      # messages-edit P4a, design 6: the worker tells /edits whether the line
      # is the user's own (CommandQueuePart#yours?): an agent's change and
      # chi answer's are refused, chi send from the user's script runs.
      it "lets only the user's own line change /edits; anyone lists" do
        session.messages = EditCases.chat_entries(EditCases.base_history)
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5)
        edited = -> { Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.any? { |entry| entry[:edits] } }

        ["agent:claude", "cli:answer"].each do |client_id|
          done = ran(JSON.parse(post_command("/edits drop t1", client_id: client_id).body)["command_id"])
          expect(done).to include(status: "error", output: Samagotchi::LLMContextBatch::Refused.text(:agent_line)), client_id
        end
        expect(ran(JSON.parse(post_command("/edits", client_id: "agent:claude").body)["command_id"])).to include(status: "ok")
        expect(edited.call).to be(false)

        done = ran(JSON.parse(post_command("/edits drop t1", client_id: "cli:send").body)["command_id"])
        expect(done).to include(status: "ok", changed: ["messages"])
        expect(done[:output]).to start_with("dropped 1 output (b")
        wait_for("the drop to be saved") { edited.call }
      end

      # The edits route's change and a typed /edits apply run on the worker
      # as the command; the JSON (its text and note) is in no event.
      it "runs the edits route's change and a typed /edits apply as /edits …, their JSON in no event" do
        session.messages = EditCases.chat_entries(EditCases.base_history)
        session.save(state_dir: tmpdir)
        start_worker(poll_interval: 5)
        ref = Samagotchi::LLMContextRefs.entry_ref(session.messages, session.messages.index { |entry| entry[:role].to_s == "user" })
        body = { client_id: "web:1", ops: [{ op: "replace", refs: [ref], text: "SECRET-TEXT" }], note: "SECRET-NOTE" }
        reply = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/edits"), JSON.generate(body),
                               "Content-Type" => "application/json", **bridge_auth(sidecar))

        expect(reply.code).to eq("202")
        done = ran(JSON.parse(reply.body)["command_id"])
        expect(done).to include(status: "ok", line: "/edits …", changed: ["messages"])
        expect(done[:output]).to start_with("edited 1 message (b")
        stored = -> { Samagotchi::Session.load(session.id, state_dir: tmpdir).messages }
        wait_for("the replace to be saved") { stored.call.any? { |entry| entry[:edits] } }

        typed = JSON.generate(ops: [{ op: "replace", refs: ["t1"], text: "TYPED-TEXT" }], note: "TYPED-NOTE")
        done = ran(JSON.parse(post_command("/edits apply #{typed}", client_id: "web:1").body)["command_id"])
        expect(done).to include(line: "/edits …")
        expect(seen.select { |e| e[:type] == :command_queued }.map { |e| e[:line] }).to eq(["/edits …", "/edits …"])
        expect(JSON.generate(seen)).not_to match(/SECRET-|TYPED-/)
      end

      it "runs /llm-context: the session keeps its own values, and the command_ran carries what the next turn runs under" do
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/llm-context strategy stale budget 64k").body)["command_id"])

        expect(done).to include(status: "ok", changed: ["llm_context"])
        expect(done[:llm_context]).to include(strategy: "stale", strategy_source: "session", budget_tokens: 64_000,
                                              own: { "strategy" => ["stale"], "budget_tokens" => 64_000 })
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).llm_context)
          .to eq(Samagotchi::LLMContextOverride.new(strategy: [:stale], budget_tokens: 64_000))
        shown = ran(JSON.parse(post_command("/llm-context").body)["command_id"])
        expect(shown).not_to have_key(:llm_context)
        # A /model switch may change it (the model's own llm_context_strategy): the chip follows.
        switched = ran(JSON.parse(post_command("/model clear").body)["command_id"])
        expect(switched).to include(changed: ["model"])
        expect(switched[:llm_context]).to include(strategy: "stale", strategy_source: "session")
        expect(shown[:output]).to start_with("llm context: stale (session)")
      end

      it "runs /thinking: the session keeps its own level, and the command_ran carries the level the next turn runs at" do
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/thinking low").body)["command_id"])

        expect(done).to include(status: "ok", changed: ["thinking"])
        expect(done[:thinking]).to eq(level: "low", source: "session", own: "low")
        expect(done[:output]).to start_with("thinking: low (session)\nFrom the next turn's start")
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).thinking).to eq(:low)
        shown = ran(JSON.parse(post_command("/thinking").body)["command_id"])
        expect(shown).not_to have_key(:thinking)
        expect(shown[:output]).to eq("thinking: low (session)")
        switched = ran(JSON.parse(post_command("/model clear").body)["command_id"])
        expect(switched[:thinking]).to include(level: "low", source: "session")
      end

      it "runs /toolkit: saved in the session, and the command_ran carries the chip's summary (nil on full)" do
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/toolkit lean").body)["command_id"])

        expect(done).to include(status: "ok", changed: ["toolkit"])
        expect(done[:toolkit]).to include(name: "lean", label: "lean", fallback: nil)
        expect(done[:toolkit][:left_out]).to include("delegate", "list_sessions")
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).toolkit).to eq(Samagotchi::Toolkit.new(name: "lean"))
        shown = ran(JSON.parse(post_command("/toolkit").body)["command_id"])
        expect(shown).not_to have_key(:toolkit)
        back = ran(JSON.parse(post_command("/toolkit full").body)["command_id"])
        expect(back).to have_key(:toolkit)
        expect(back[:toolkit]).to be_nil
      end

      it "runs /reasoning-history: the session keeps its own level, and the command_ran carries the level (nil on a native host)" do
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/reasoning-history all").body)["command_id"])

        expect(done).to include(status: "ok", changed: ["reasoning_history"])
        # This spec's model runs on the native loop, which ignores the level: the web hides its chip.
        expect(done).to have_key(:reasoning_history)
        expect(done[:reasoning_history]).to be_nil
        expect(done[:output]).to start_with("reasoning history: all (session)")
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).reasoning_history).to eq(:all)
        shown = ran(JSON.parse(post_command("/reasoning-history").body)["command_id"])
        expect(shown).not_to have_key(:reasoning_history)

        allow(engine).to receive(:reasoning_history_explained)
          .and_return(Samagotchi::SettingExplained.new(level: :all, source: "session", own: :all))
        switched = ran(JSON.parse(post_command("/model clear").body)["command_id"])
        expect(switched[:reasoning_history]).to eq(level: "all", source: "session", own: "all")
      end

      # Who may send a session command as a message (CommandIntake): a
      # person and chi answer; a delegate's or a schedule's ! line is
      # refused (the Bridge's 403, the worker's command_ran error) and its
      # /word line is the model's text.
      describe "a command line from a sender that may not send commands" do
        def turn_from(prompt, client_id)
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                         JSON.generate(session_id: session.id, prompt: prompt, client_id: client_id),
                         "Content-Type" => "application/json", **bridge_auth(sidecar))
        end

        def ran_line(line)
          wait_for("#{line} to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == line } }
          seen.find { |e| e[:type] == :command_ran && e[:line] == line }
        end

        let(:marker) { File.join(tmpdir, "T1_MARKER") }

        it "refuses a delegate's shell line at the Bridge and in an input file, never running it" do
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "!touch #{marker}", client_id: "system:schedule:abc")
          start_worker(poll_interval: 5)

          done = ran_line("!touch #{marker}")
          expect(done).to include(status: "error", output: Samagotchi::CommandIntake::REFUSED, client_id: "system:schedule:abc")
          expect(File.exist?(marker)).to be(false)
          expect(turns).to be_empty

          reply = turn_from("!touch #{marker}", "delegate:abcd1234")
          expect(reply.code).to eq("403")
          expect(JSON.parse(reply.body)).to eq("error" => "command_not_permitted", "detail" => Samagotchi::CommandIntake::REFUSED)
          expect(File.exist?(marker)).to be(false)
        end

        it "runs a delegate's /word line as a turn: the model reads it" do
          start_worker(poll_interval: 5)

          reply = turn_from("/model Qwen3-14B", "delegate:abcd1234")

          expect(reply.code).to eq("202")
          expect(JSON.parse(reply.body)).to have_key("enqueued_id")
          expect(next_turn.first).to eq("/model Qwen3-14B")
          expect(events_seen.none? { |e| e[:type] == :command_ran }).to be(true)
        end

        it "still runs a person's shell line (chi send -m, a TUI) and chi answer's command" do
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "!echo from-tui", client_id: "tui:9")
          start_worker(poll_interval: 5)

          expect(ran_line("!echo from-tui")).to include(status: "ok")
          expect(turn_from("!echo from-send", "cli:send").code).to eq("202")
          expect(ran_line("!echo from-send")).to include(status: "ok", output: include("from-send"))
          expect(turn_from("/parent-answers hard", "cli:answer").code).to eq("202")
          expect(ran_line("/parent-answers hard")).to include(status: "ok", changed: ["parent_answers"])
        end
      end

      # An agent (agent:<name>) sends session commands as chi send did, but
      # never a ! line: refused before it is queued, at each intake.
      describe "an agent's command line" do
        def turn_from(prompt, client_id)
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                         JSON.generate(session_id: session.id, prompt: prompt, client_id: client_id),
                         "Content-Type" => "application/json", **bridge_auth(sidecar))
        end

        let(:marker) { File.join(tmpdir, "AGENT_MARKER") }

        it "refuses its ! line with a 403 at POST /turn and POST /command, in an input file as a command_ran error" do
          Samagotchi::SessionInbox.write_input(session_dir, prompt: "!touch #{marker}", client_id: "agent:claude")
          start_worker(poll_interval: 5)
          wait_for("the file's line to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == "!touch #{marker}" } }
          expect(seen.find { |e| e[:type] == :command_ran }).to include(status: "error", output: Samagotchi::CommandIntake::REFUSED)

          reply = turn_from("!touch #{marker}", "agent:claude")
          expect(reply.code).to eq("403")
          expect(JSON.parse(reply.body)).to eq("error" => "command_not_permitted", "detail" => Samagotchi::CommandIntake::REFUSED)
          command = post_command("!touch #{marker}", client_id: "agent:claude")
          expect(command.code).to eq("403")
          expect(JSON.parse(command.body)["detail"]).to eq(Samagotchi::CommandIntake::REFUSED)
          expect(File.exist?(marker)).to be(false)
          expect(turns).to be_empty
        end

        it "names the driver (/driver) only from a user at a UI: chi send's and an agent's are refused" do
          start_worker(poll_interval: 5)
          [["cli:send", "/driver claude"], ["agent:claude", "/driver codex"]].each do |client_id, line|
            expect(turn_from(line, client_id).code).to eq("202")
            wait_for("#{line} to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == line } }
            expect(seen.find { |e| e[:type] == :command_ran && e[:line] == line })
              .to include(status: "error", output: Samagotchi::DriverCommand::REFUSED)
          end
          done = ran(JSON.parse(post_command("/driver claude").body)["command_id"])
          expect(done).to include(status: "ok", changed: ["driver"])
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).driver).to eq("agent:claude")
        end

        it "runs its session command (/parent-answers hard) as a command" do
          start_worker(poll_interval: 5)
          expect(turn_from("/parent-answers hard", "agent:claude").code).to eq("202")
          wait_for("the command to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == "/parent-answers hard" } }
          expect(seen.find { |e| e[:type] == :command_ran }).to include(status: "ok", changed: ["parent_answers"])
        end
      end

      describe "/reload (hot reload A2)" do
        def outcome(**fields)
          Samagotchi::Plugin::Reload::Outcome.new(kind: :reloaded, bundle: "spikey", running: "a" * 64, code_hash: "b" * 64,
                                                  counts: { commands: 1 }, **fields)
        end

        it "carries the new command list and the plugins' line that stands now when they changed" do
          allow(engine).to receive(:reload_plugin) do
            engine.command_registry.register("/spikey-new", "new", source: "spikey") { |_args| "new" }
            outcome(commands_changed: true, warnings_changed: true)
          end
          allow(engine).to receive(:plugin_warning).and_return("plugin plugin.rb (bundle other) failed to load (x)")
          start_worker(poll_interval: 5)

          done = ran(JSON.parse(post_command("/reload spikey", client_id: "web:1").body)["command_id"])

          expect(done).to include(status: "ok", changed: %w[commands plugin_warnings],
                                  plugin_warning: "plugin plugin.rb (bundle other) failed to load (x)")
          expect(done[:commands]).to eq(engine.command_registry.listing)
          expect(done[:commands].map { |item| item[:name] }).to include("/spikey-new", "/reload")
        end

        it "carries neither when nothing of them changed, and refuses chi send" do
          allow(engine).to receive(:reload_plugin).and_return(outcome)
          start_worker(poll_interval: 5)

          done = ran(JSON.parse(post_command("/reload spikey").body)["command_id"])
          refused = ran(JSON.parse(post_command("/reload spikey", client_id: "cli:send").body)["command_id"])

          expect(done).to include(status: "ok", changed: [])
          expect(done.keys).not_to include(:commands, :plugin_warning)
          expect(refused).to include(status: "error", output: Samagotchi::ReloadCommand::REFUSED)
          expect(engine).to have_received(:reload_plugin).once
        end

        it "refuses a card's action from a web tab: a button never reloads" do
          allow(engine).to receive(:reload_plugin).and_return(outcome)
          start_worker(poll_interval: 5)

          done = ran(JSON.parse(post_command("/reload spikey", client_id: "web:1", card: true).body)["command_id"])

          expect(done).to include(status: "error", output: Samagotchi::ReloadCommand::CARD_REFUSED)
          expect(engine).not_to have_received(:reload_plugin)
        end

        it "typed during a turn, waits for its end and runs after it" do
          allow(engine).to receive(:reload_plugin).and_return(outcome)
          start_worker(poll_interval: 5)
          post_turn("slow")
          expect(next_turn&.first).to eq("slow")

          command_id = JSON.parse(post_command("/reload spikey").body)["command_id"]
          wait_for("the command to queue") { events_seen.any? { |e| e[:type] == :command_queued && e[:command_id] == command_id } }
          release << true
          done = ran(command_id)

          types = seen.map { |e| e[:type] }
          expect(seen.find { |e| e[:type] == :command_queued && e[:command_id] == command_id }).to include(waits: "turn_end")
          expect(types.index(:turn_completed)).to be < types.index(:command_ran)
          expect(done).to include(status: "ok", queued: true)
        end
      end

      describe "a command's output in its command_ran" do
        let(:limit) { described_class::COMMAND_OUTPUT_LIMIT }

        def output_of(text)
          engine.command_registry.register("/long", "a long reply", source: "b") { |_args| text }
          start_worker(poll_interval: 5)
          ran(JSON.parse(post_command("/long").body)["command_id"])
        end

        it "keeps a real command's long listing whole (/guardrails with a bundle's rules ends past 4 KB)" do
          listing = "#{"  1. a rule\n" * 1000}System 1 (on):"
          expect(listing.length).to be > 4096

          done = output_of(listing)

          expect(done[:output]).to eq(listing)
          expect(done).not_to have_key(:output_truncated)
        end

        it "ends what it cuts with a line saying so, at a line boundary" do
          line = "a line of ten thousand\n"
          text = line * ((limit / line.length) + 100)

          done = output_of(text)

          kept, cut_line = done[:output].rpartition("\n").values_at(0, 2)
          expect(kept).to end_with("ten thousand")
          expect(cut_line).to eq("[cut: #{kept.length} of #{text.length} chars: a command's output stops here]")
          expect(kept.length).to be <= limit
          expect(done[:output_truncated]).to be(true)
        end

        it "cuts one long line where it must, and says so too" do
          text = "x" * (limit + 10)

          done = output_of(text)

          expect(done[:output]).to eq("#{"x" * limit}\n[cut: #{limit} of #{limit + 10} chars: a command's output stops here]")
        end

        it "doesn't throw away most of the room for a line boundary near the start" do
          text = "short\n#{"x" * (limit * 2)}"

          done = output_of(text)

          expect(done[:output]).to start_with("short\nxxx").and include("[cut: #{limit} of #{text.length} chars")
        end

        it "takes invalid bytes: the event stays one a stream can write" do
          done = output_of("a\xFFb\n")

          expect(done[:output]).to eq("a?b\n")
          expect { JSON.generate(done) }.not_to raise_error
        end

        it "cuts output with invalid bytes" do
          done = output_of("#{"\xFF\n" * limit}more\n")

          expect(done[:output].lines.last).to start_with("[cut: ")
          expect { JSON.generate(done) }.not_to raise_error
        end
      end

      it "runs a plugin command, and the cards it shows follow its command_ran (as its output)" do
        engine.command_registry.register("/hi", "greet", source: "b") do |_args|
          engine.show_card(source: "b", title: "Hi card")
          "hi"
        end
        start_worker(poll_interval: 5)

        command_id = JSON.parse(post_command("/hi").body)["command_id"]
        done = ran(command_id)
        wait_for("the command's card") { events_seen.any? { |e| e[:type] == :card } }
        card = seen.find { |e| e[:type] == :card }
        expect(done).to include(status: "ok", output: "hi")
        expect(card).to include(title: "Hi card", in_turn: false)
        expect(card[:event_seq]).to eq(done[:event_seq] + 1)
      end

      it "marks a card's action card: true on its command_queued and command_ran (the UIs show no echo)" do
        start_worker(poll_interval: 5)

        command_id = JSON.parse(post_command("/model", card: true).body)["command_id"]
        done = ran(command_id)
        queued = seen.find { |e| e[:type] == :command_queued && e[:command_id] == command_id }
        expect([queued[:card], done[:card]]).to eq([true, true])
        plain = ran(JSON.parse(post_command("/model", card: "yes").body)["command_id"])
        expect(plain).not_to have_key(:card)
      end

      # chi send --new -m "/model x", the web start page's first message.
      it "reports a model alias beside the resolved model ref" do
        allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("quick" => "Qwen3-14B")
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/model quick").body)["command_id"])

        expect(done).to include(model_name: "Qwen3-14B", model_alias: "quick")
      end

      it "runs a session command given as the first prompt as the command; the session is idle after it" do
        session.messages = []
        session.last_prompt = "/model Qwen3-14B"
        session.status = Samagotchi::Session::STATUS_RUNNING
        session.save(state_dir: tmpdir)

        start_worker(poll_interval: 5)

        wait_for("the command to run") { events_seen.any? { |e| e[:type] == :command_ran } }
        done = seen.find { |e| e[:type] == :command_ran }
        expect(done).to include(line: "/model Qwen3-14B", status: "ok", model_name: "Qwen3-14B", client_id: Samagotchi::ClientId::FIRST_PROMPT)
        expect(turns).to be_empty
        saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        expect([saved.model_name, saved.status, saved.last_prompt]).to eq(["Qwen3-14B", Samagotchi::Session::STATUS_IDLE, ""])
      end

      describe "a failing save" do
        include_context "failing session saves"

        it "stays up when a first-prompt command's saves fail" do
          session.messages = []
          session.last_prompt = "/model Qwen3-14B"
          session.status = Samagotchi::Session::STATUS_RUNNING
          session.save(state_dir: tmpdir)
          saves_fail!

          start_worker(poll_interval: 5)

          wait_for("the command to run") { events_seen.any? { |e| e[:type] == :command_ran } }
          expect(seen.find { |e| e[:type] == :command_ran }).to include(line: "/model Qwen3-14B", model_name: "Qwen3-14B")
          expect(failed_saves).to include(:initial_command)
          expect(@thread).to be_alive

          saves_fail!(false)
          expect(ran(JSON.parse(post_command("/model").body)["command_id"])).to include(status: "ok")
        end

        it "stays up when the save after a command fails" do
          start_worker(poll_interval: 5)
          saves_fail!

          done = ran(JSON.parse(post_command("/model Qwen3-14B").body)["command_id"])

          expect(done).to include(model_name: "Qwen3-14B")
          wait_for("the command's save to fail") { failed_saves.include?(:command) }
          expect(@thread).to be_alive

          saves_fail!(false)
          post_turn("after")
          wait_for("the after turn to be saved") { saved_messages.include?("after") }
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).model_name).to eq("Qwen3-14B")
        end
      end

      # A message queued as a file while no worker was up (chi send).
      it "runs a session command from an input file as the command, for its sender" do
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "/model Qwen3-14B", client_id: "cli:send",
                                                                enqueued_id: "e1", state_dir: tmpdir)
        start_worker(poll_interval: 5)

        wait_for("the command to run") { events_seen.any? { |e| e[:type] == :command_ran } }
        expect(seen.find { |e| e[:type] == :command_ran }).to include(line: "/model Qwen3-14B", client_id: "cli:send",
                                                                      status: "ok")
        expect(turns).to be_empty
      end

      it "ends a wait for a command delivered through an input file" do
        Samagotchi::SessionManager.write_turn_input(session.id, prompt: "/model Qwen3-14B", client_id: "cli:send",
                                                                enqueued_id: "e1", state_dir: tmpdir)
        start_worker(poll_interval: 5)
        wait_for("the command to run") { events_seen.any? { |e| e[:type] == :command_ran } }
        expect(turns).to be_empty

        result = Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 0.1,
                                             poll_interval: 0.01, turn: "e1")

        expect([result.status, result.outcome]).to eq([:no_reply, "completed"])
      end

      it "runs a command an input file carries before the next file's turn, not busy" do
        ["one", "/model Qwen3-14B", "two"].each do |prompt|
          Samagotchi::SessionInbox.write_input(session_dir, prompt: prompt, client_id: "cli:send", now: next_stamp)
        end
        start_worker(poll_interval: 5)

        expect(next_turn&.first).to eq("one")
        expect(next_turn&.first).to eq("two")
        done = nil
        wait_for("the command to run") { done = events_seen.find { |e| e[:type] == :command_ran } }
        expect(done).to include(line: "/model Qwen3-14B", status: "ok")
        started_two = seen.index { |e| e[:type] == :turn_started && e[:prompt] == "two" }
        expect(seen.index(done)).to be < started_two
      end

      it "refuses lines that aren't commands, and other sessions" do
        start_worker(poll_interval: 5)

        expect(post_command("hello").code).to eq("400")
        expect(post_command("/stats").code).to eq("400")
        expect(post_command("/model", session_id: "other").code).to eq("404")
      end

      it "switches the model, saves it on the session and reports it" do
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("/model Qwen3-14B").body)["command_id"])

        expect(done).to include(status: "ok", changed: ["model"], model_name: "Qwen3-14B")
        expect(engine.effective_model_name).to eq("Qwen3-14B")
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).model_name).to eq("Qwen3-14B")
        expect(engine.session_state_snapshot[:model_name]).to eq("Qwen3-14B")
      end

      it "runs !cmd in the worker and keeps its output for the next turn" do
        allow(Samagotchi::Tools::Execute).to receive(:call).with("echo hi", hash_including(env: {}, handed_over_by: "shell")).and_return("hi\n")
        start_worker(poll_interval: 5)

        done = ran(JSON.parse(post_command("!echo hi").body)["command_id"])

        expect(done).to include(status: "ok", output: "hi\n", changed: ["messages"])
        saved = -> { Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.map { |m| m[:content] } }
        wait_for("the shell command's output to be saved") { saved.call == ["!(echo hi)\nhi\n"] }
      end

      describe "a shell command that takes its time (:command_started)" do
        let(:finish) { Queue.new }
        let(:commands_run) { [] }

        before do
          allow(Samagotchi::Tools::Execute).to receive(:call) do |command, **|
            commands_run << command
            finish.pop
            "out of #{command}\n"
          end
        end

        def snapshot = @worker.instance_variable_get(:@bridge).snapshot
        def id_of(reply) = JSON.parse(reply.body)["command_id"]
        def of(command_id) = events_seen.select { |e| e[:command_id] == command_id }.map { |e| e[:type] }

        def started(command_id)
          wait_for("command #{command_id} to start") { of(command_id).include?(:command_started) }
          seen.find { |e| e[:type] == :command_started && e[:command_id] == command_id }
        end

        it "is announced before it runs, and is the snapshot's running_command until it ran" do
          start_worker(poll_interval: 5)
          command_id = id_of(post_command("! sleep 15"))

          expect(started(command_id)).to include(client_id: "tui:9", line: "! sleep 15", at: be_a(String))
          expect(snapshot[:running_command]).to include(command_id: command_id, client_id: "tui:9", line: "! sleep 15")
          expect(of(command_id)).to eq(%i[command_queued command_started])
          finish << true
          expect(ran(command_id)).to include(output: "out of sleep 15\n")
          expect(snapshot[:running_command]).to be_nil
        end

        it "is a line of /running, which doesn't wait for it" do
          start_worker(poll_interval: 5)
          started(id_of(post_command("! sleep 15")))

          expect(ran(id_of(post_command("/running")))[:output]).to match(/\A  ! sleep 15 .* started by you, the next message waits for it$/)
          finish << true
        end

        it "tells the UIs that a command sent meanwhile waits for it, and runs it next" do
          start_worker(poll_interval: 5)
          first = id_of(post_command("!a"))
          started(first)
          second = id_of(post_command("! b"))
          model = id_of(post_command("/model Qwen3-14B"))
          wait_for("both to queue") { of(model).any? }

          expect(seen.select { |e| e[:type] == :command_queued }.map { |e| e.values_at(:command_id, :waits) })
            .to eq([[first, nil], [second, "command_end"], [model, "command_end"]])
          expect(snapshot[:queued_commands].map { |c| c[:command_id] }).to eq([second, model])
          finish << true
          started(second)
          finish << true
          ran(model)
          expect(commands_run).to eq(%w[a b])
          # Only a shell line has a start: /model draws as it did.
          expect(of(model)).to eq(%i[command_queued command_ran])
          expect(snapshot[:queued_commands]).to eq([])
        end

        it "says so when it starts after the turn it waited for" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")
          command_id = id_of(post_command("!ls"))
          release << true

          expect(started(command_id)).to include(queued: true)
          expect(seen.map { |e| e[:type] }.index(:turn_completed)).to be < seen.map { |e| e[:type] }.index(:command_started)
          finish << true
          expect(ran(command_id)).to include(queued: true)
        end

        it "isn't announced for a line that doesn't run: !rollback, a refused sender's, a card's action" do
          start_worker(poll_interval: 0.02) # the refused line is written without a wake: the poll finds it
          ran(id_of(post_command("!rollback")))
          Samagotchi::SessionManager.write_turn_input(session.id, prompt: "!ls", client_id: "agent:claude", state_dir: tmpdir)
          wait_for("the refused line") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == "!ls" } }
          finish << true
          ran(id_of(post_command("!ls", card: true)))

          expect(seen.map { |e| e[:type] }).not_to include(:command_started)
        end
      end

      describe "stopping the running shell command (POST /session/:id/command/stop)" do
        def stop(command_id)
          reply = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command/stop"),
                                 JSON.generate(command_id: command_id), "Content-Type" => "application/json", **bridge_auth(sidecar))
          [reply.code, JSON.parse(reply.body)]
        end

        it "kills it, keeps its output so far in the conversation, and runs what waited" do
          ready = File.join(tmpdir, "ready")
          start_worker(poll_interval: 5)
          command_id = JSON.parse(post_command("! echo begun; touch #{ready}; sleep 31.81").body)["command_id"]
          wait_for("the command to be at its sleep") { File.exist?(ready) }
          waiting = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]

          expect(stop("another")).to eq(["409", { "error" => "not_running", "command_id" => "another" }])
          expect(stop(waiting).first).to eq("409")
          expect(stop(command_id)).to eq(["202", { "status" => "stop_requested", "command_id" => command_id }])

          expect(ran(command_id)[:output]).to start_with("Error: command stopped by the user after").and include("begun")
          expect(ran(waiting)).to include(status: "ok")
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.last[:content]).to include("Error: command stopped by the user after")
          expect(stop(command_id).first).to eq("409")
          expect(system("pgrep", "-f", "sleep 31.81", out: File::NULL)).to be(false)
        end
      end

      describe "a shell command past its time limit (it goes on as a background task)" do
        include TaskDirs

        let(:runtime) { Samagotchi::Tools::TaskRuntime }
        let(:line) { "! echo begun; until [ -e go ]; do sleep 0.05; done; echo over" }

        around { |example| with_task_dir { example.run } }

        before do
          stub_const("Samagotchi::Worker::WAKE_START_GRACE", 0)
          allow(Samagotchi::Tools::Execute).to receive(:timeout_seconds).and_return(1)
        end

        def id_of(reply) = JSON.parse(reply.body)["command_id"]
        def saved = Samagotchi::Session.load(session.id, state_dir: tmpdir).messages
        def record(id) = runtime.get_record(id).first
        def note = engine.messages_checkpoint.find { |m| m[:source].to_s.start_with?("task ") }

        def stop(command_id)
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command/stop"),
                         JSON.generate(command_id: command_id), "Content-Type" => "application/json", **bridge_auth(sidecar)).code
        end

        def moved
          done = ran(id_of(post_command(line)))
          [done, Samagotchi::TaskTranscript.handed_over_id(done[:output])]
        end

        it "is the session's task, in the list too; what waited runs; its end leaves a note and starts no turn" do
          start_worker(poll_interval: 0.05)
          first = post_command(line)
          waiting = id_of(post_command("!echo next"))
          done = ran(id_of(first))
          id = Samagotchi::TaskTranscript.handed_over_id(done[:output])

          expect(done[:output]).to eq("Still running at the 1s limit: moved to a background task, not killed.\ntask_id: #{id}\n" \
                                      "chi adds a note here when it ends on its own, while this session runs.\n" \
                                      "stdout (so far, tail):\nbegun")
          expect(ran(waiting)[:output]).to include("next")
          expect(record(id)).to have_attributes(running?: true, handed_over_by: "shell")
          expect(saved.find { |m| m[:task_id] }).to include(role: "user", task_id: id, content: "!(#{line.delete_prefix("! ")})\n#{done[:output]}")
          expect(ran(id_of(post_command("/running")))[:output]).to match(/echo begun.*task, started by you, pid \d+$/)
          expect(@worker.send(:input_pending?)).to be(false)
          expect(@worker.instance_variable_get(:@task_wakes).watch.holding).to eq([])

          FileUtils.touch("go")
          wait_for("the note of its end") { note }
          expect(note[:content]).to match(/finished: exit 0 after \ds \(your user's ! command, moved to a background task at its 1s limit\)\.$/)
            .and include("over").and(satisfy { |text| !text.include?("chi started this turn") })
          expect(turns).to be_empty
        end

        # The session owns the task by the saved message alone.
        it "is saved before its command_ran goes out" do
          start_worker(poll_interval: 5)
          saves = []
          allow(@worker).to receive(:announce_command).and_wrap_original do |original, *args, **fields|
            saves << saved.any? { |m| m[:task_id] }
            original.call(*args, **fields)
          end
          moved
          expect(saves).to eq([true])
        end

        it "leaves no note with session.task_wakes: off, and doesn't promise one" do
          allow(Samagotchi::TaskWatch).to receive(:mode).and_return("off")
          start_worker(poll_interval: 5)
          done, id = moved

          expect(done[:output].lines[2]).to eq("stdout (so far, tail):\n")
          expect(@worker.instance_variable_get(:@task_wakes).watch.ids).to eq([])
          expect(record(id)).to be_running
        end

        it "is killed at the limit with execute.on_timeout: kill" do
          allow(Samagotchi::Config).to receive(:get).and_call_original
          allow(Samagotchi::Config).to receive(:get).with("execute.on_timeout").and_return("kill")
          start_worker(poll_interval: 5)
          done = ran(id_of(post_command(line)))

          expect(done[:output]).to start_with("Error: command timed out after 1s\n").and end_with("stdout:\nbegun\n")
          wait_for("the command to be saved") { saved.last }
          expect(saved.last).not_to have_key(:task_id)
          expect(runtime.list_records).to eq([])
        end

        it "is stopped by /running stop with the pid the list prints, by its owner only; no note then" do
          start_worker(poll_interval: 0.05)
          _done, id = moved
          pid = ran(id_of(post_command("/running")))[:output][/pid (\d+)$/, 1]

          expect(ran(id_of(post_command("/running stop #{pid}", client_id: "agent:claude")))[:output]).to eq("Only you can stop it: type it yourself.")
          expect(record(id)).to be_running
          expect(ran(id_of(post_command("/running stop #{pid}")))[:output]).to start_with("Stopped: echo begun")
          expect(record(id)).to be_stopped_by_user
          expect(ran(id_of(post_command("/running stop #{pid}")))[:output]).to eq("No background task with pid #{pid}.")
          wait_for("the watch to drop it") { @worker.instance_variable_get(:@task_wakes).watch.ids.empty? }
          expect(note).to be_nil
        end

        # chi web's Stop: the sheet's list (GET holds) and its Stop all.
        it "is named first by GET holds and ended by POST holds/stop, with no note" do
          start_worker(poll_interval: 0.05)
          _done, id = moved
          model_task = Samagotchi::TaskWatch::Running.new(id: "t1", command: "npm test", age_seconds: 120)
          allow(@worker.instance_variable_get(:@task_wakes).watch).to receive(:running).and_return([model_task])
          allow(runtime).to receive(:stop_task).and_call_original
          allow(runtime).to receive(:stop_task).with("t1", by: "user").and_return([record(id), nil])
          url = "http://127.0.0.1:#{port}/session/#{session.id}/holds"

          holds = JSON.parse(Net::HTTP.get(URI(url), bridge_auth(sidecar)))["holds"]
          expect(holds.map { |hold| [hold["kind"], hold["items"].map { |item| item["id"] }] }).to eq([["background_tasks", [id, "t1"]]])
          expect(holds.first["items"].first["label"]).to start_with("echo begun")

          reply = Net::HTTP.post(URI("#{url}/stop"), "{}", "Content-Type" => "application/json", **bridge_auth(sidecar))
          expect(JSON.parse(reply.body)["stopped"]["tasks"]).to match([start_with("echo begun"), "npm test"])
          expect(record(id)).to be_stopped_by_user
          expect(Samagotchi::ProcessGroup.alive?(record(id).pid)).to be(false)
          wait_for("the watch to drop it") { @worker.instance_variable_get(:@task_wakes).watch.ids.empty? }
          expect(note).to be_nil
        end

        it "is named and stopped alone with session.task_wakes: queue: Stop all stops only what the list names" do
          allow(Samagotchi::TaskWatch).to receive(:mode).and_return("queue")
          start_worker(poll_interval: 0.05)
          _done, id = moved
          model_task = Samagotchi::TaskWatch::Running.new(id: "t1", command: "npm test", age_seconds: 120)
          allow(@worker.instance_variable_get(:@task_wakes).watch).to receive(:running).and_return([model_task])

          expect(@worker.send(:stop_sheet_tasks).map(&:id)).to eq([id])
        end

        it "neither holds a plain /exit nor is stopped by it" do
          start_worker(poll_interval: 0.05)
          _done, id = moved

          expect(@worker.send(:exit_request, "tui:1", stop: true)).to be_nil
          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
          expect(record(id)).to be_running
        end

        it "is ended by a Stop that comes while it is handed over (answered 202), with no note" do
          start_worker(poll_interval: 5)
          command_id = nil
          codes = []
          allow(runtime).to(receive(:adopt).and_wrap_original { |original, task| original.call(task).tap { codes << stop(command_id) } })
          command_id = id_of(post_command(line))
          id = Samagotchi::TaskTranscript.handed_over_id(ran(command_id, timeout: 10)[:output])

          expect(codes).to eq(["202"])
          expect(record(id)).to have_attributes(status: "stopped", stopped_by_user?: true)
          expect(Samagotchi::ProcessGroup.alive?(record(id).pid)).to be(false)
          expect(@worker.instance_variable_get(:@task_wakes).watch.ids).to eq([])
          expect(stop(command_id)).to eq("409")
        end

        it "runs on when the session is stopped while it is handed over, as every task does" do
          signals = Samagotchi::WorkerSignals.new(hard_exit: -> {})
          start_worker(poll_interval: 5, signals: signals)
          allow(runtime).to receive(:adopt).and_wrap_original do |original, task|
            original.call(task).tap do
              signals.fire("TERM")
              wait_for("the signal to reach the command") do
                @worker.instance_variable_get(:@shell_stop).instance_variable_get(:@cancellation).cancelled?
              end
            end
          end
          post_command(line)

          expect(death_of(@thread)).to be_nil
          Samagotchi::BackgroundThread.list(name: "signal:TERM").each { |thread| join!(thread, "the signal's thread") }
          id = saved.last[:task_id]
          expect(record(id)).to be_running
        end
      end

      describe "a signal while a shell command runs" do
        let(:signals) { Samagotchi::WorkerSignals.new(hard_exit: -> {}) }
        let(:ready) { File.join(tmpdir, "ready") }

        def stop_during(line, **worker)
          start_worker(poll_interval: 5, signals: signals, **worker)
          post_command(line)
          wait_for("the command to be at its sleep") { File.exist?(ready) }
          waiting = JSON.parse(post_command("!touch #{ready}.next").body)["command_id"]
          yield if block_given?
          signals.fire("TERM")
          expect(death_of(@thread)).to be_nil
          Samagotchi::BackgroundThread.list(name: "signal:TERM").each { |thread| join!(thread, "the signal's thread") }
          left = @thread.value
          expect(events_seen.none? { |e| e[:type] == :command_started && e[:command_id] == waiting }).to be(true)
          [left, Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.last&.dig(:content)]
        end

        # The stop's short grace (0.5 s) is a turn's, which the stop already
        # canceled; nobody had told the command yet, and one that ignores
        # TERM takes 1 s more to go.
        it "keeps the line and its output of a session stop's, also when the command ignores TERM" do
          left, text = stop_during("! trap '' TERM; echo begun; touch #{ready}; for i in $(seq 300); do sleep 0.1; done # 31.82") do
            Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          end

          expect(left).to eq(:stopped)
          expect(text).to start_with("!(trap '' TERM; echo begun;")
            .and match(/^Error: command stopped as the session was stopped after \d+s \(killed; rerun it if still needed\)\nstdout:\nbegun$/)
          expect(system("pgrep", "-f", "sleep 0.1; done # 31.82", out: File::NULL)).to be(false)
        end

        it "names a bare signal as one" do
          left, text = stop_during("! echo begun; touch #{ready}; sleep 31.83")

          expect(left).to eq(:signal)
          expect(text).to match(/^Error: command stopped by a signal to chi after \d+s .*\nstdout:\nbegun$/)
        end

        it "leaves a message that waits behind the command unclaimed on disk; the next worker runs it, once" do
          left, = stop_during("! touch #{ready}; sleep 31.84") do
            expect(post_turn("run the tests").code).to eq("202")
            Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          end

          expect(left).to eq(:stopped)
          expect(Samagotchi::SessionInbox.waiting_inputs(session_dir).map { |entry| entry[:prompt] }).to eq(["run the tests"])
          expect(Samagotchi::SessionInbox.claimed_input_files(session_dir)).to be_empty
          expect(turns).to be_empty

          Samagotchi::Session.clear_stopped(session.id, state_dir: tmpdir)
          start_worker(poll_interval: 0.02)
          expect(next_turn&.first).to eq("run the tests")
          wait_for("its file to go") { Dir.glob(File.join(session_dir, "input", "*.json*")).empty? }
          expect(turns).to be_empty
        end
      end

      it "rolls a cancelled turn back with !rollback" do
        start_worker(poll_interval: 5)
        post_turn("cancel me")
        wait_for("the turn_canceled event") { events_seen.any? { |e| e[:type] == :turn_canceled } }

        done = ran(JSON.parse(post_command("!rollback").body)["command_id"])

        expect(done).to include(output: "salvaged turn discarded; restored pre-turn state", changed: ["messages"])
        wait_for("the canceled turn taken out of the session") { saved_messages.empty? }
      end

      it "refuses !rollback and /more while a turn runs: at the turn's next iteration boundary" do
        start_worker(poll_interval: 5)
        post_turn("slow")
        expect(next_turn&.first).to eq("slow")

        rollback = JSON.parse(post_command("!rollback").body)["command_id"]
        continue = JSON.parse(post_command("/more").body)["command_id"]
        release << true

        expect(ran(rollback)).to include(status: "busy", output: "busy: Ctrl-C the turn first, then !rollback")
        expect(ran(continue)).to include(status: "busy", output: "busy: wait for the turn to end")
        expect(ran(continue)).not_to have_key(:queued)
        # The released turn's end may still be on its way (a slow runner).
        wait_for("the turn_completed event") { events_seen.any? { |e| e[:type] == :turn_completed } }
        types = seen.map { |e| e[:type] }
        expect(types.index(:command_ran)).to be < types.index(:turn_completed)
        expect(seen.find { |e| e[:type] == :command_queued && e[:line] == "!rollback" }).not_to have_key(:waits)
      end

      # The turn-end warm-up (TurnStages::Warmup#after) would prefill a
      # prompt the queued change throws away (all of it on Gemma).
      it "counts a command queued mid-turn (/thinking low) as a next turn waiting: no warm-up then" do
        start_worker(poll_interval: 5)
        expect(engine.next_turn_waiting.call).to be(false)
        post_turn("slow, no boundary")
        expect(next_turn&.first).to eq("slow, no boundary")

        # --yes: on this native Gemma, with a reply in the session, the change would ask first.
        command_id = JSON.parse(post_command("/thinking low --yes").body)["command_id"]
        wait_for("the queued command to count as a next turn waiting") { engine.next_turn_waiting.call }
        release << true

        expect(ran(command_id)).to include(status: "ok", changed: ["thinking"], queued: true)
        wait_for("the queued command to have run") { !engine.next_turn_waiting.call }
      end

      describe "a change that restarts the prompt cache (CacheConfirm)" do
        before { allow(engine).to receive_messages(thinking_cache_cost: :full, history?: true) }

        def post_turn_from(prompt, client_id)
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/turn"),
                         JSON.generate(session_id: session.id, prompt: prompt, client_id: client_id),
                         "Content-Type" => "application/json", **bridge_auth(sidecar))
        end

        def ran_line(line)
          wait_for("#{line} to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == line } }
          seen.find { |e| e[:type] == :command_ran && e[:line] == line }
        end

        it "asks a web tab or a TUI first: nothing changes, and the command_ran carries the line that applies it" do
          start_worker(poll_interval: 5)

          asked = ran(JSON.parse(post_command("/thinking low", client_id: "web:tab").body)["command_id"])
          expect(asked).to include(status: "ok", changed: [])
          expect(asked[:confirm]).to include(line: "/thinking low --yes", title: "Switch thinking to low?", button: "Switch thinking")
          expect(asked[:confirm][:text]).to end_with("Nothing has changed yet: send `/thinking low --yes` to apply.")
          expect(asked[:confirm][:body]).to end_with("Nothing has changed yet.")
          expect(asked).not_to have_key(:thinking)
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).thinking).to be_nil

          applied = ran(JSON.parse(post_command("/thinking low --yes", client_id: "web:tab").body)["command_id"])
          expect(applied).to include(changed: ["thinking"])
          expect(applied).not_to have_key(:confirm)
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).thinking).to eq(:low)
        end

        it "applies chi send's (POST /turn from cli:send) and a card's at once" do
          start_worker(poll_interval: 5)

          post_turn_from("/thinking low", "cli:send")
          expect(ran_line("/thinking low")).to include(changed: ["thinking"])
          expect(ran(JSON.parse(post_command("/thinking high", client_id: "web:tab", card: true).body)["command_id"]))
            .to include(changed: ["thinking"])
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).thinking).to eq(:high)
        end

        it "applies a command that came in an input file from chi send" do
          start_worker(poll_interval: 0.02)
          Samagotchi::SessionManager.write_turn_input(session.id, prompt: "/thinking off", client_id: "cli:send", state_dir: tmpdir)

          expect(ran_line("/thinking off")).to include(changed: ["thinking"])
          expect(ran_line("/thinking off")).not_to have_key(:confirm)
        end

        it "asks a web tab whose command waited for the running turn's end, once it ends" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          command_id = JSON.parse(post_command("/thinking low", client_id: "web:tab").body)["command_id"]
          release << true

          expect(ran(command_id)).to include(queued: true, changed: [], confirm: include(line: "/thinking low --yes"))
        end
      end

      it "refuses while a turn runs: at the latest when it ends" do
        start_worker(poll_interval: 5)
        post_turn("slow, no boundary")
        expect(next_turn&.first).to eq("slow, no boundary")

        command_id = JSON.parse(post_command("!rollback").body)["command_id"]
        release << true

        expect(ran(command_id)).to include(status: "busy")
      end

      describe "a setting command or !cmd while a turn runs (queued)" do
        def started(prompt) = seen.index { |e| e[:type] == :turn_started && e[:prompt] == prompt }
        def ran_at(command_id) = seen.index { |e| e[:type] == :command_ran && e[:command_id] == command_id }

        it "waits for the turn's end, past its iteration boundaries, then runs marked queued" do
          start_worker(poll_interval: 5)
          post_turn("slow")
          expect(next_turn&.first).to eq("slow")

          # --yes: the session has a reply by then, so a TUI's plain /model would ask (CacheConfirm).
          command_id = JSON.parse(post_command("/model Qwen3-14B --yes").body)["command_id"]
          release << true

          done = ran(command_id)
          expect(done).to include(status: "ok", changed: ["model"], model_name: "Qwen3-14B", queued: true)
          expect(seen.find { |e| e[:type] == :command_queued && e[:command_id] == command_id }).to include(waits: "turn_end")
          expect(seen.index { |e| e[:type] == :turn_completed }).to be < ran_at(command_id)
          expect(seen.count { |e| e[:type] == :command_ran }).to eq(1)
        end

        # D1: arrival order with prompts that become later turns.
        it "runs after a prompt sent before it and before one sent after it" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          post_turn("before")
          command_id = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          post_turn("after")
          release << true

          expect(next_turn&.first).to eq("before")
          expect(next_turn&.first).to eq("after")
          expect(ran(command_id)).to include(status: "ok", queued: true)
          wait_for("the after turn to start") { started("after") }
          expect(started("before")).to be < ran_at(command_id)
          expect(ran_at(command_id)).to be < started("after")
        end

        # D4: running it would close the rollback window the turn left.
        it "drops a queued !cmd after a canceled turn, and still runs a queued /model" do
          start_worker(poll_interval: 5)
          post_turn("slow, then canceled")
          expect(next_turn&.first).to eq("slow, then canceled")

          shell = JSON.parse(post_command("!echo hi").body)["command_id"]
          model = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          release << true

          expect(ran(shell)).to include(status: "dropped", output: "turn canceled: !echo hi not run; send it again",
                                        queued: true)
          expect(ran(model)).to include(status: "ok", queued: true)
          rollback = ran(JSON.parse(post_command("!rollback").body)["command_id"])
          expect(rollback).to include(output: "salvaged turn discarded; restored pre-turn state")
        end

        it "is dropped, not left waiting, when the worker leaves (a stop)" do
          start_worker(poll_interval: 0.05)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          command_id = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)
          release << true

          expect(join!(@thread, "the worker").value).to eq(:stopped)
          expect(ran(command_id)).to include(status: "dropped", queued: true,
                                             output: "dropped: the session's worker stopped before it ran")
        end

        it "runs /callback at once with its whole address; no event holds the address, a turn running or not" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          address = "http://127.0.0.1:5000/callback?code=ONE-TIME-CODE&state=s"
          command_id = JSON.parse(post_command("/callback #{address}").body)["command_id"]
          expect(ran(command_id)).to include(status: "error", output: "no sign-in is waiting", line: "/callback …", anytime: true)
          release << true
          expect(JSON.generate(seen)).not_to include("ONE-TIME-CODE")
        end

        # D1: an idle command that came just after the turn ended stays behind
        # one still waiting for a prompt sent before it.
        it "runs in arrival order: a ready command waits behind one still waiting for its prompt file" do
          worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir)
          queue = Thread::Queue.new
          waiting = cmd(command_id: "x", line: "/model X", mid_turn: :queue, after_file: "20261008000000000000001.json")
          queue << waiting << cmd(command_id: "y", line: "/model Y", mid_turn: :loop)
          File.write(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR, waiting.after_file), "{}")
          worker.instance_variable_set(:@command_queue, queue)
          worker.instance_variable_set(:@engine, engine)
          worker.instance_variable_set(:@event_log, engine.event_log)

          expect(worker.send(:next_ready_command)).to be_nil
          expect(queue.size).to eq(2)
          File.delete(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR, waiting.after_file))
          expect([worker.send(:next_ready_command), worker.send(:next_ready_command)].map(&:command_id)).to eq(%w[x y])
        end

        # Queued idle just as the turn began (on_command saw no turn running).
        it "marks one queued idle just before the turn began as waiting, and drops its !cmd after a canceled turn" do
          worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir)
          queue = Thread::Queue.new
          queue << cmd(command_id: "a", client_id: "web:1", line: "!ls", mid_turn: :loop, after_seq: 0)
          queue << cmd(command_id: "b", client_id: "web:1", line: "/model X", mid_turn: :loop, after_seq: 0)
          worker.instance_variable_set(:@command_queue, queue)
          worker.instance_variable_set(:@engine, engine)
          worker.instance_variable_set(:@event_log, engine.event_log)
          worker.instance_variable_set(:@turn_end_seq, 0)

          worker.send(:refuse_queued_commands, mid_turn: true)
          waits = events_seen.select { |e| e[:type] == :command_queued }
          expect(waits.map { |e| [e[:command_id], e[:waits]] }).to eq([%w[a turn_end], %w[b turn_end]])
          expect(events_seen.none? { |e| e[:type] == :command_ran }).to be(true)

          worker.instance_variable_set(:@turn_end_seq, engine.event_count + 1)
          worker.instance_variable_set(:@turn_end_type, :turn_canceled)
          worker.send(:refuse_queued_commands)
          expect(events_seen.find { |e| e[:type] == :command_ran })
            .to include(command_id: "a", status: "dropped", queued: true, output: "turn canceled: !ls not run; send it again")
          expect(queue.size).to eq(1)
          expect(queue.pop).to have_attributes(command_id: "b", mid_turn: :queue)
        end

        # P0: the filter holds the event log, so a command the Bridge queues
        # meanwhile (on_command, under that lock) stays behind the kept ones.
        it "keeps arrival order when refusing: a command queued during the filter goes behind the kept ones" do
          worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir)
          queue = Thread::Queue.new
          queue << cmd(command_id: "k1", client_id: "web:1", line: "/model X", mid_turn: :queue, after_seq: 0)
          queue << cmd(command_id: "r", client_id: "web:1", line: "!rollback", mid_turn: :refuse, after_seq: 0)
          queue << cmd(command_id: "k2", client_id: "web:1", line: "/model Y", mid_turn: :queue, after_seq: 0)
          worker.instance_variable_set(:@command_queue, queue)
          worker.instance_variable_set(:@engine, engine)
          worker.instance_variable_set(:@event_log, engine.event_log)
          worker.instance_variable_set(:@turn_end_seq, 0)
          arrival = nil
          allow(engine.event_log).to receive(:announce).and_wrap_original do |original, event, *rest|
            if event[:command_id] == "r" && arrival.nil?
              # The Bridge queues a command as the busy one is answered.
              arrival = Thread.new { engine.event_log.synchronize { queue << cmd(command_id: "n", line: "/model Z", mid_turn: :queue) } }
              wait_for("the arrival to wait for the event log") { arrival.status == "sleep" }
            end
            original.call(event, *rest)
          end

          worker.send(:refuse_queued_commands, mid_turn: true)
          join!(arrival, "the arrival")

          expect(events_seen.find { |e| e[:type] == :command_ran }).to include(command_id: "r", status: "busy")
          expect(Array.new(queue.size) { queue.pop.command_id }).to eq(%w[k1 k2 n])
        end

        it "is in the snapshot until it ran" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          command_id = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          snapshot = -> { @worker.instance_variable_get(:@bridge).snapshot }
          during = snapshot.call
          release << true
          ran(command_id)

          expect(during[:queued_commands]).to eq([{ command_id: command_id, client_id: "tui:9", line: "/model Qwen3-14B", waits: "turn_end" }])
          expect(snapshot.call[:queued_commands]).to eq([])
        end
      end

      describe "an anytime command that leaves a note (/objectives)" do
        it "wakes the idle loop: the note goes in well before the fallback tick" do
          start_worker(poll_interval: 30)
          command_id = JSON.parse(post_command("/objectives set A | B").body)["command_id"]
          ran(command_id)
          wait_for("the list note in the conversation") { events_seen.any? { |e| e[:type] == :context_added && e[:source] == "objectives" } }
        end
      end

      describe "a show form (/model, /models, … alone) while a turn runs" do
        it "runs at once beside the turn, marked anytime, and a setting form waits for the turn's end" do
          allow(engine.host_registry).to receive(:list_all_models).and_return({})
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          shown = ran(JSON.parse(post_command("/model").body)["command_id"])
          listed = ran(JSON.parse(post_command("/models qwen").body)["command_id"])
          still_running = engine.turn_running?
          setting = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          release << true

          expect(still_running).to be(true)
          expect(shown).to include(status: "ok", anytime: true, changed: [])
          expect(shown[:output]).to start_with("runtime model:")
          expect(listed).to include(status: "ok", output: "no hosts configured", anytime: true)
          expect(seen.find { |e| e[:type] == :command_queued && e[:line] == "/model" }).to include(anytime: true)
          expect(ran(setting)).to include(status: "ok", queued: true)
          queued = seen.find { |e| e[:type] == :command_queued && e[:line] == "/model Qwen3-14B" }
          expect(queued).to include(waits: "turn_end")
          expect(queued).not_to have_key(:anytime)
        end

        it "runs on the loop in order when idle: /model X then /model shows X" do
          start_worker(poll_interval: 5)
          switch = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          shown = ran(JSON.parse(post_command("/model").body)["command_id"])

          expect(ran(switch)).to include(status: "ok")
          expect(shown[:output]).to start_with("runtime model: Qwen3-14B")
          expect(shown).not_to have_key(:anytime)
          expect(seen.find { |e| e[:type] == :command_queued && e[:line] == "/model" }).not_to have_key(:anytime)
        end
      end

      # chi.command private: true (docs/plugins.md): a held POST /command runs
      # it now on its own thread and answers it in the reply; it is never
      # announced, holds no Restart and no idle exit, and is joined as the
      # worker leaves.
      describe "a private command (held)" do
        let(:gate) { Queue.new }

        before do
          engine.command_registry.register("/pp", "private", anytime: true, private_command: true, source: "b",
                                                             params: Samagotchi::Commands::Params.build("/pp", name: { rest: true })) do |values|
            "pp answer: #{values["name"]} link=LINKMARK"
          end
          engine.command_registry.register("/phang", "private, waits for the gate", anytime: true, private_command: true,
                                                                                     source: "b") do |_args|
            gate.pop
            "phang done LINKMARK"
          end
        end

        def post_held(line, values: nil)
          body = { line: line, client_id: "web:1", held: true }
          body[:values] = values if values
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command"),
                         JSON.generate(body), "Content-Type" => "application/json", **bridge_auth(sidecar))
        end

        it "answers in the reply beside a running turn, with values, and announces nothing" do
          start_worker(poll_interval: 5)
          post_turn("slow")
          expect(next_turn&.first).to eq("slow")

          response = post_held("/pp NAMEMARK")
          by_name = post_held("/pp", values: { "name" => "Bo" })
          still_running = engine.turn_running?
          release << true

          expect(still_running).to be(true)
          expect([response.code, JSON.parse(response.body)])
            .to eq(["200", { "status" => "ok", "output" => "pp answer: NAMEMARK link=LINKMARK", "field" => nil, "reply" => nil }])
          expect(JSON.parse(by_name.body)["output"]).to eq("pp answer: Bo link=LINKMARK")
          wait_for("the turn_completed event") { events_seen.any? { |e| e[:type] == :turn_completed } }
          expect(seen.map { |e| e[:type] }).not_to include(:command_queued, :command_ran)
          expect(JSON.generate(seen)).not_to include("NAMEMARK", "LINKMARK")
        end

        # ctx.reply: the asker's 200 carries it whole; no event, log line or
        # file of the run has a word of it (the secret's text, label and
        # note, a row's title), nor any Log call at any level.
        it "answers a reply in the held answer alone, and no file of the run has its words" do
          require "samagotchi/plugin/reply"
          logged = []
          allow(Samagotchi::Log).to receive(:log).and_wrap_original do |log, *args, **kw|
            logged << [args, kw].inspect
            log.call(*args, **kw)
          end
          engine.command_registry.register("/preply", "private, a reply", anytime: true, private_command: true, source: "b",
                                                                          params: Samagotchi::Commands::Params.build("/preply", who: {})) do |values|
            Samagotchi::Plugin::Reply.build(
              rows: [{ title: "RPLROW7Q #{values["who"]}", dot: true }],
              actions: [{ label: "Cap", row: 0, command: "/preply", ask: ["who"] }],
              secret: { text: "https://h/j/RPLSECRET7Q", label: "RPLLABEL7Q", note: "RPLNOTE7Q", qr: true },
              commands: engine.command_registry
            )
          end
          start_worker(poll_interval: 5)

          response = post_held("/preply RPLNAME7Q")
          body = JSON.parse(response.body)
          expect(body).to include("status" => "ok", "output" => "", "field" => nil)
          expect(body["reply"]["secret"]).to eq("text" => "https://h/j/RPLSECRET7Q", "label" => "RPLLABEL7Q", "note" => "RPLNOTE7Q",
                                                "qr" => true)
          expect(body["reply"]["rows"].first).to include("title" => "RPLROW7Q RPLNAME7Q", "dot" => "on")
          expect(body["reply"]["actions"].first).to include("private" => true, "ask" => [include("name" => "who")])

          expect(seen.map { |e| e[:type] }).not_to include(:command_queued, :command_ran)
          expect(JSON.generate(seen)).not_to match(/RPLSECRET7Q|RPLLABEL7Q|RPLNOTE7Q|RPLROW7Q|RPLNAME7Q/)
          expect(logged.grep(/RPLSECRET7Q|RPLLABEL7Q|RPLNOTE7Q|RPLROW7Q|RPLNAME7Q/)).to eq([])
          files = [tmpdir, SPEC_XDG_STATE_HOME].flat_map { |dir| Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH) }
                                               .select { |path| File.file?(path) }
          expect(files).not_to be_empty
          found = files.select { |path| File.binread(path).match?(/RPLSECRET7Q|RPLLABEL7Q|RPLNOTE7Q|RPLROW7Q|RPLNAME7Q/n) }
          expect(found).to eq([])
        end

        # The participants bundle's /participants and /share (phase 2b), the
        # bundle installed: over the held road, the link in the asker's
        # answer alone (no event, log line or file has its token), and the
        # participant in participants.json.
        it "runs the participants bundle's /participants and /share: the link in the reply alone", :participants_installed do
          logged = []
          allow(Samagotchi::Log).to receive(:log).and_wrap_original do |log, *args, **kw|
            logged << [args, kw].inspect
            log.call(*args, **kw)
          end
          # The engine loaded the installed bundle (the example's tag).
          expect(engine.command_registry.lookup("/share").source).to eq("participants")
          start_worker(poll_interval: 5)
          web = { base: "http://127.0.0.1:4567/", lan: false }
          post = lambda do |line|
            Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/command"),
                           JSON.generate(line: line, client_id: "web:1", held: true, web: web),
                           "Content-Type" => "application/json", **bridge_auth(sidecar))
          end

          listed = JSON.parse(post.call("/participants").body)
          expect(listed).to include("status" => "ok")
          expect(listed.dig("reply", "body")).to start_with("Nobody yet.")
          shared = JSON.parse(post.call("/share Alex --cap 2").body)
          expect(shared).to include("status" => "ok", "field" => nil)
          link = shared.dig("reply", "secret", "text")
          token = link[/token=(chp_[^#&]+)/, 1]
          expect(link).to eq("http://127.0.0.1:4567/?token=#{token}#s=#{session.id}")
          expect(shared.dig("reply", "secret", "note")).to end_with("the link opens on this machine only.")
          expect(shared.dig("reply", "rows").map { |row| row["title"] }).to eq(["Alex"])
          expect(shared.dig("reply", "rows", 0, "sub")).to start_with("$0.00 of $2.00")

          expect(seen.map { |e| e[:type] }).not_to include(:command_queued, :command_ran)
          expect(JSON.generate(seen)).not_to include(token)
          expect(logged.grep(/#{token}|\?token=/o)).to eq([])
          files = [tmpdir, SPEC_XDG_STATE_HOME].flat_map { |dir| Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH) }
                                               .select { |path| File.file?(path) }
          expect(files.select { |path| File.binread(path).include?(token) || File.binread(path).include?("?token=") }).to eq([])
          sidecar_file = File.join(session_dir, "participants.json")
          expect(File.read(sidecar_file)).to include("Alex")
        end

        # Not a StandardError: the asker still gets an answer at once, by the
        # error's class only (no words of its message), not a false 504.
        it "answers a handler that raises NotImplementedError or LoadError as an error, at once" do
          engine.command_registry.register("/pni", "private, not built", anytime: true, private_command: true, source: "b") do |_args|
            raise NotImplementedError, "SECRETWORDS"
          end
          engine.command_registry.register("/pload", "private, a missing file", anytime: true, private_command: true,
                                                                                source: "b") do |_args|
            raise LoadError, "SECRETWORDS"
          end
          start_worker(poll_interval: 5)

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          answers = [post_held("/pni"), post_held("/pload")].map { |r| [r.code, JSON.parse(r.body)] }
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < Samagotchi::PrivateRun::WAIT
          expect(answers).to eq([["200", { "status" => "error", "output" => "/pni: NotImplementedError", "field" => nil, "reply" => nil }],
                                 ["200", { "status" => "error", "output" => "/pload: LoadError", "field" => nil, "reply" => nil }]])
        end

        it "gives up at the limit, refuses a fifth, holds no Restart or idle exit, and logs a late end by name only" do
          stub_const("Samagotchi::PrivateRun::WAIT", 0.2)
          allow(Samagotchi::Log).to receive(:info).and_call_original
          start_worker(poll_interval: 5)
          answers = Array.new(4) { Thread.new { post_held("/phang NAMEMARK") } } # thread-ok: four askers at once, joined below
          wait_for("four private runs") { engine.private_running == 4 }
          fifth = post_held("/pp x")
          idle_exit = @worker.instance_variable_get(:@idle_exit)

          expect([fifth.code, JSON.parse(fifth.body)["error"]]).to eq(%w[409 private_busy])
          expect(answers.map { |t| JSON.parse(join!(t, "an asker").value.body)["error"] }).to eq(["command_timeout"] * 4)
          expect(engine.anytime_running?).to be(false)
          expect(idle_exit.hold_for_restart).to be_nil
          expect(idle_exit.hold_for_request(requester: "tui:9")).to be_nil # an /exit, as the idle exit, sees no private run

          4.times { gate << true }
          wait_for("the runs to end") { engine.private_running.zero? }
          wait_for("the late lines") do
            RSpec::Mocks.space.proxy_for(Samagotchi::Log).messages_arg_list.count { |args| args[1] == "private_command_late" } == 4
          end
          expect(Samagotchi::Log).to have_received(:info).with(:worker, "private_command_late", command: "/phang", seconds: kind_of(Float))
                                                         .exactly(4).times
          expect(JSON.parse(post_held("/pp y").body)["status"]).to eq("ok")
          expect(seen.map { |e| e[:type] }).not_to include(:command_queued, :command_ran)
        end
      end

      describe "an anytime command (D8)" do
        before do
          engine.command_registry.register("/side", "a side question", anytime: true, source: "b") do |args|
            engine.show_card(source: "b", title: "side card")
            "side: #{args}"
          end
        end

        it "names its thread after the command, never after what was typed" do
          engine.command_registry.register("/threadname", "its thread's name", anytime: true, source: "b") { |_args| Thread.current.name }
          start_worker(poll_interval: 5)

          done = ran(JSON.parse(post_command("/threadname my secret words").body)["command_id"])

          expect(done).to include(status: "ok", output: "anytime-command:/threadname")
        end

        it "answers /running beside a running turn, without its own thread" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          done = ran(JSON.parse(post_command("/running").body)["command_id"])

          expect(done).to include(status: "ok")
          expect(done[:output]).to match(/\A  Turn: slow, no boundary +\S/).and match(/^  \d+ other chi threads\z/)
          release << true
        end

        it "refuses a non-human shell line routed through the anytime path" do
          marker = File.join(tmpdir, "anytime-shell-marker")
          allow(engine.command_registry).to receive(:anytime?).and_wrap_original do |original, line|
            line.start_with?("!touch ") || original.call(line)
          end
          start_worker(poll_interval: 5)

          # The Bridge refuses it before it is queued (CommandIntake.allowed?);
          # Worker#command_result's own refusal stays the layer behind it.
          response = post_command("!touch #{marker}", client_id: "delegate:abcd1234")

          expect(response.code).to eq("403")
          expect(JSON.parse(response.body)).to include("error" => Samagotchi::CommandIntake::REFUSED_ERROR,
                                                       "detail" => Samagotchi::CommandIntake::REFUSED)
          expect(events_seen.count { |event| event[:type] == :command_ran }).to eq(0)
          expect(File.exist?(marker)).to be(false)
        end

        it "passes sender flags to the command runner" do
          start_worker(poll_interval: 5)
          commands = @worker.instance_variable_get(:@commands)
          flags = []
          allow(commands).to receive(:run).and_wrap_original do |original, *args, **kwargs|
            flags << kwargs.slice(:as_parent, :user_ui)
            original.call(*args, **kwargs)
          end
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          parent = ran(JSON.parse(post_command("/side parent", client_id: "cli:answer").body)["command_id"])
          user = ran(JSON.parse(post_command("/side user", client_id: "web:1").body)["command_id"])
          release << true

          expect(parent).to include(status: "ok", anytime: true)
          expect(user).to include(status: "ok", anytime: true)
          expect(flags).to eq([{ as_parent: true, user_ui: false }, { as_parent: false, user_ui: true }])
        end

        ["slow", "slow, no boundary"].each do |prompt|
          it "runs at once while a turn runs (#{prompt}), never busy, its cards announced between its queued and ran" do
            start_worker(poll_interval: 5)
            post_turn(prompt)
            expect(next_turn&.first).to eq(prompt)

            done = ran(JSON.parse(post_command("/side q").body)["command_id"])
            still_running = engine.turn_running?
            release << true

            expect(still_running).to be(true)
            expect(done).to include(status: "ok", output: "side: q")
            wait_for("the turn_completed event") { events_seen.any? { |e| e[:type] == :turn_completed } }
            card = seen.find { |e| e[:type] == :card }
            expect(card).to include(title: "side card", in_turn: false, anytime: true)
            queued = seen.find { |e| e[:type] == :command_queued }
            expect(queued).to include(line: "/side q", anytime: true)
            expect(queued[:event_seq]).to be < card[:event_seq]
            expect(card[:event_seq]).to be < done[:event_seq]
            expect(done).to include(anytime: true)
            expect(seen.count { |e| e[:type] == :command_ran }).to eq(1)
          end
        end

        it "is waited for as the worker leaves on /exit: its command_ran is announced (P2 (d))" do
          gate = Queue.new
          engine.command_registry.register("/slowside", "a slow side question", anytime: true, source: "b") do |_args|
            gate.pop
            "slow side done"
          end
          start_worker(poll_interval: 5)
          command_id = JSON.parse(post_command("/slowside").body)["command_id"]
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/exit"),
                         JSON.generate(client_id: "tui:9"), "Content-Type" => "application/json", **bridge_auth(sidecar))
          # In its teardown: the Engine's shutdown joins the command.
          wait_for("the worker to reach its Engine's shutdown") { @thread.backtrace.to_a.any? { |frame| frame.include?("shutdown'") } }
          expect(@thread).to be_alive # waiting for the command
          gate << true

          expect(join!(@thread, "the worker").value).to eq(:exit_requested)
          expect(ran(command_id)).to include(status: "ok", output: "slow side done", anytime: true)
        end

        # D3 of the session title plan: /title saves beside the turn, and the
        # turn's own saves keep it.
        it "names the session at once while a turn runs, and the turn's end save keeps the title" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          done = ran(JSON.parse(post_command("/title Coordinator").body)["command_id"])
          during = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          still_running = engine.turn_running?
          release << true

          expect(still_running).to be(true)
          expect(done).to include(status: "ok", output: "title: Coordinator", anytime: true, changed: ["title"],
                                  title: "Coordinator")
          expect(during).to have_attributes(title: "Coordinator", status: Samagotchi::Session::STATUS_RUNNING)
          wait_for("the turn to be saved") { saved_messages.include?("OK") }
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).title).to eq("Coordinator")
        end

        it "turns the recap off at once while a turn runs, saved beside it, and the turn's end save keeps it" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")

          done = ran(JSON.parse(post_command("/recap off").body)["command_id"])
          during = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          still_running = engine.turn_running?
          release << true

          expect(still_running).to be(true)
          expect(done).to include(status: "ok", anytime: true, changed: ["recap"])
          expect(engine.recap).to be_nil
          expect(during.settings.core).to eq("recap.enabled" => false)
          wait_for("the turn to be saved") { saved_messages.include?("OK") }
          expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).settings.core).to eq("recap.enabled" => false)
        end

        it "runs between turns too, and a normal command still waits its turn" do
          start_worker(poll_interval: 5)
          post_turn("slow, no boundary")
          expect(next_turn&.first).to eq("slow, no boundary")
          normal = JSON.parse(post_command("/model Qwen3-14B").body)["command_id"]
          side = ran(JSON.parse(post_command("/side").body)["command_id"])
          release << true

          expect(side).to include(status: "ok", output: "side: ")
          expect(ran(normal)).to include(status: "ok", queued: true)
          expect(ran(JSON.parse(post_command("/side again").body)["command_id"])).to include(status: "ok", output: "side: again")
        end
      end

      it "runs commands queued before a prompt first" do
        start_worker(poll_interval: 5)
        # Written without a wake (another process); the command wakes the loop.
        Samagotchi::SessionManager.write_turn_input(session.id, client_id: nil, prompt: "after", state_dir: tmpdir)
        command_id = JSON.parse(post_command("/model").body)["command_id"]

        expect(next_turn&.first).to eq("after")
        types = events_seen.map { |e| e[:type] }
        expect(ran(command_id)).to include(status: "ok")
        expect(types.index(:command_ran)).to be < types.index(:turn_started)
      end

      describe "/more" do
        before do
          allow(engine).to receive(:recap_awaiting_continue=) { |seam| @recap_offer_seam = seam }
          start_worker(poll_interval: 5)
          post_turn("long task")
          wait_for("the continue offer") { events_seen.any? { |e| e[:type] == :continue_offered } }
        end

        it "runs the continue turn on yes, for whoever answered" do
          done = ran(JSON.parse(post_command("/more yes", client_id: "web:2").body)["command_id"])

          expect(done).to include(status: "ok")
          wait_for("the second turn to complete") { turns.size >= 2 && events_seen.count { |e| e[:type] == :turn_completed } == 2 }
          resolved = seen.find { |e| e[:type] == :continue_resolved }
          expect(resolved).to include(decision: "resume", client_id: "web:2")
          started = seen.select { |e| e[:type] == :turn_started }
          # The offer turn's id: the continue turn is that turn's.
          offer_id = started.first.dig(:origin, :enqueued_id)
          expect(offer_id).to be_a(String)
          expect(started.last).to include(continue: true, prompt: nil, origin: { client_id: "web:2", enqueued_id: offer_id })
          wait_for("the continued turn to be saved") { saved_messages == ["long task", "r1", "OK"] }
        end

        # A page or a terminal of 0.230.0 answers with /continue, and no
        # enqueued_id; a line typed in the page's composer carries one.
        it "takes an older page's /continue yes as the answer, and never one typed in its composer" do
          typed = ran(JSON.parse(post_command("/continue yes", client_id: "web:2", enqueued_id: Samagotchi::SessionInbox.new_enqueued_id).body)["command_id"])
          expect(typed).to include(status: "error", output: Samagotchi::ContinueLine::NOT_HERE)
          sent = ran(JSON.parse(post_command("/continue yes", client_id: "cli:send").body)["command_id"])
          expect(sent).to include(status: "error", output: Samagotchi::ContinueLine::NOT_HERE)
          expect(seen.map { |e| e[:type] }).not_to include(:continue_resolved)

          expect(ran(JSON.parse(post_command("/continue yes", client_id: "web:2").body)["command_id"])).to include(status: "ok")
          wait_for("the second turn to complete") { turns.size >= 2 && events_seen.count { |e| e[:type] == :turn_completed } == 2 }
        end

        it "brings an archived session back when a user answers it" do
          Samagotchi::ArchiveStore.archive(session.id, state_dir: tmpdir)
          ran(JSON.parse(post_command("/more no", client_id: "web:2").body)["command_id"])

          # Un-archived after command_ran and the session's save: wait for it.
          eventually { expect(Samagotchi::ArchiveStore.archived?(session_dir)).to be(false) }
        end

        it "tells the recap an offer is open, and records activity when no ends it, so a new recap follows" do
          expect(@recap_offer_seam.call).to be(true)
          seq = engine.activity_seq
          ran(JSON.parse(post_command("/more no").body)["command_id"])

          expect(@recap_offer_seam.call).to be(false)
          # Recorded after command_ran and the session's save: wait for it.
          wait_for("the activity mark") { engine.activity_seq > seq }
        end

        it "keeps the interrupted turn on no, with a note (D3)" do
          done = ran(JSON.parse(post_command("/more no").body)["command_id"])

          expect(done).to include(output: "turn not continued; its work so far stays (!rollback erases it)", changed: ["messages"])
          expect(seen.find { |e| e[:type] == :continue_resolved }).to include(decision: "abort", client_id: "tui:9")
          wait_for("the not-continued note to be saved") { saved_messages == ["long task", "r1", Samagotchi::TurnNote.not_continued[:content]] }
        end

        it "asks again on anything else, with the offer still open" do
          done = ran(JSON.parse(post_command("/more maybe").body)["command_id"])

          expect(done).to include(status: "error", output: "answer yes, no, or no, <reason>")
          expect(seen.map { |e| e[:type] }).not_to include(:continue_resolved)
        end

        # POST /answer's /more reaches Bridge#queue_command, which has no
        # intake check (WorkerInbound queues through it on the loop thread as
        # the worker leaves): it must start no thread the Engine's shutdown
        # could miss. Every form of it runs on the loop, idle or mid-turn.
        it "runs an answer's /more on the loop, never on an anytime or private thread" do
          registry = engine.command_registry
          ["/more yes", "/more no", "/more no, too slow"].each do |line|
            expect([registry.anytime?(line), registry.mid_turn(line), registry.private_command?(line)])
              .to match([false, satisfy { |policy| policy != :anytime }, false])
          end
          allow(engine).to receive(:spawn_anytime).and_call_original
          allow(engine).to receive(:spawn_private).and_call_original
          asked = wait_for("the continue question") { events_seen.find { |e| e[:type] == :question_requested } }

          answer = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/answer"),
                                  JSON.generate(id: asked[:pending_question][:id], selected: ["Continue"], client_id: "web:2"),
                                  "Content-Type" => "application/json", **bridge_auth(sidecar))

          expect(answer.code).to eq("200")
          wait_for("the continue to resolve") { events_seen.any? { |e| e[:type] == :continue_resolved } }
          queued = seen.find { |e| e[:type] == :command_queued && e[:line].to_s.start_with?("/more") }
          expect(queued).not_to include(:anytime)
          expect(engine).not_to have_received(:spawn_anytime)
          expect(engine).not_to have_received(:spawn_private)
        end
      end

      # The worker's pass found no command, then the answer's /more yes
      # and a prompt both came in before it listed the input files (a slow
      # pass under parallel load): the command queued first still runs first.
      it "runs an answer's /more queued before a prompt first, though both came in after the pass looked for commands" do
        start_worker(poll_interval: 5)
        inbound = @worker.instance_variable_get(:@inbound)
        armed = false
        reached = Queue.new
        gate = Queue.new
        engine.subscribe(observer: ->(event) { armed = true if event[:type] == :question_requested })
        # The pass absorbs notes after it ran the queued commands and before
        # it lists the input files: hold it there once the question is out.
        allow(inbound).to receive(:absorb_notes).and_wrap_original do |original, *args|
          if armed
            armed = false
            reached << true
            gate.pop
          end
          original.call(*args)
        end
        post_turn("long task")
        expect(pop!(reached, "the notes' look")).to be(true)

        asked = events_seen.find { |e| e[:type] == :question_requested }
        answer = Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/answer"),
                                JSON.generate(id: asked[:pending_question][:id], selected: ["Continue"], client_id: "web:2"),
                                "Content-Type" => "application/json", **bridge_auth(sidecar))
        expect(answer.code).to eq("200")
        post_turn("something else")
        gate << :go

        wait_for("the third turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 3 }
        started = seen.select { |e| e[:type] == :turn_started }
        expect(started[1]).to include(continue: true)
        expect(started[2]).to include(prompt: "something else")
      end

      # The offer as a question on the desk (kind continue): what chi send
      # --wait, chi answer, the lists and the web's badge read.
      describe "the step-limit question" do
        before do
          start_worker(poll_interval: 5)
          post_turn("long task")
          wait_for("the continue question") { events_seen.any? { |e| e[:type] == :question_requested } }
        end

        def saved_session = Samagotchi::Session.load(session.id, state_dir: tmpdir)
        def question = seen.find { |e| e[:type] == :question_requested }[:pending_question]

        def post_answer(selected, freeform: nil, client_id: "web:2", id: question[:id])
          Net::HTTP.post(URI("http://127.0.0.1:#{port}/session/#{session.id}/answer"),
                         JSON.generate(id: id, selected: selected, freeform: freeform, client_id: client_id),
                         "Content-Type" => "application/json", **bridge_auth(sidecar))
        end

        def continue_ran(line)
          wait_for("#{line} to run") { events_seen.any? { |e| e[:type] == :command_ran && e[:line] == line } }
          seen.find { |e| e[:type] == :command_ran && e[:line] == line }
        end

        it "opens after the turn's after_turn hooks ran (check-in closes its card there), so the two never stand together" do
          seen_by_hook = []
          engine.hooks.register_persistent(:after_turn) do |_event|
            seen_by_hook << engine.pending_question
          end
          # A second turn that runs out too: the first question went as it started.
          post_turn("long task")
          wait_for("the second continue question") { events_seen.count { |e| e[:type] == :question_requested } == 2 }

          expect(seen_by_hook).to eq([nil])
        end

        it "is pending in the file as the session goes idle, with the turn's limit, and no reply is written" do
          expect(question).to include(kind: "continue", header: "Step limit", options: %w[Continue Stop], limit: Samagotchi::IterationLimit::DEFAULT,
                                      allow_freeform: true)
          expect(question[:question])
            .to start_with("The turn ran out of iterations (#{Samagotchi::IterationLimit::DEFAULT} steps) before it answered. Continue it?")
          expect(question[:question]).to include("Prompt: long task")
          expect(seen.find { |e| e[:type] == :question_requested }).to include(standing: true)
          # Every save from the turn's end on has it: no idle write without it.
          wait_for("the session to be saved idle") { saved_session.status == "idle" }
          expect(saved_session.pending_question).to have_attributes(id: question[:id], kind: "continue")
          expect(saved_session.last_turn.to_file).to include("exhausted" => true, "limit" => Samagotchi::IterationLimit::DEFAULT)
          expect(Samagotchi::ReplyWait.newest_reply(session.id, state_dir: tmpdir)).to be_nil
        end

        it "runs the continue turn on Continue, as a card's /more yes for whoever answered" do
          expect(post_answer(["Continue"]).code).to eq("200")

          done = continue_ran("/more yes")
          expect(done).to include(status: "ok", client_id: "web:2", card: true)
          wait_for("the second turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 2 }
          expect(seen.find { |e| e[:type] == :continue_resolved }).to include(decision: "resume", client_id: "web:2")
          started = seen.select { |e| e[:type] == :turn_started }
          offer_id = started.first.dig(:origin, :enqueued_id)
          expect(started.last).to include(continue: true, origin: { client_id: "web:2", enqueued_id: offer_id })
          wait_for("the continued turn saved, its question gone") { saved_messages == ["long task", "r1", "OK"] && saved_session.pending_question.nil? }
          # Its last_turn and reply are the offer turn's: a wait on that turn gets them.
          expect(saved_session.last_turn.enqueued_id).to eq(offer_id)
          expect(Samagotchi::SessionInbox.reply_for(session_dir, offer_id)).to end_with("-#{offer_id}.txt")
        end

        # The continued turn's first boundary, as the kernel reads it.
        def answer_continue_with(text, client_id:)
          drained = Queue.new
          allow(backend).to receive(:complete) do |messages:, pending_input:, **|
            drained << pending_input.call(at_answer: false)
            Samagotchi::LLM::ModelResult.new(text: "OK", conversation: messages + [{ role: "model", content: "OK" }],
                                             exhausted: false, pending_tool_calls: false, tool_activity: [], canceled: false)
          end
          expect(post_answer(["Continue"], freeform: text, client_id: client_id).code).to eq("200")
          wait_for("the second turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 2 }
          drained.pop
        end

        it "runs the continue turn on Continue with a text, which joins that turn as a steer from the user" do
          expect(answer_continue_with("also check the specs", client_id: "web:2"))
            .to eq([{ text: "also check the specs", source: "user" }])
          # turn_completed goes out before the turn lets go (release_turn):
          # a steer is refused once no turn runs.
          wait_for("the turn to end") { !engine.turn_running? }
          expect(engine.steer("late", source: "x")).to be(false)
        end

        it "labels the steer as the parent agent's when chi answer sent the Continue" do
          expect(answer_continue_with("also check the specs", client_id: "cli:answer"))
            .to eq([{ text: "also check the specs", source: "parent_agent" }])
        end

        it "stops on Stop: no turn runs, last_turn says not_continued, and a wait on it ends" do
          baseline = Samagotchi::ReplyWait.baseline_of(saved_session, question_id: question[:id])
          waited = Thread.new do
            Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 5, poll_interval: 0.02,
                                                   baseline: baseline)
          end
          expect(post_answer(["Stop"], freeform: "enough for now", client_id: "cli:answer").code).to eq("200")

          expect(continue_ran("/more no, enough for now")).to include(status: "ok")
          result = waited.value
          expect(result.to_h).to include(status: :no_reply, outcome: "not_continued")
          expect(Samagotchi::ParentReport.status(result)).to eq("not_continued")
          expect(Samagotchi::ParentReport.exit_status(result)).to eq(0)
          expect(turns.size).to eq(1)
          expect(saved_session.pending_question).to be_nil
        end

        it "ends a wait on the offer turn (turn:) at a Stop: its not_continued last_turn carries the turn's id" do
          offer_id = seen.find { |e| e[:type] == :turn_started }.dig(:origin, :enqueued_id)
          expect(Samagotchi::ReplyWait.own_turn(saved_session, session_dir: session_dir)).to eq(offer_id)
          baseline = Samagotchi::ReplyWait.baseline_of(saved_session, question_id: question[:id])
          waited = Thread.new do
            Samagotchi::ReplyWait.call(session.id, state_dir: tmpdir, cursor: nil, timeout: 5, poll_interval: 0.02,
                                                   baseline: baseline, turn: offer_id)
          end
          expect(post_answer(["Stop"], client_id: "cli:answer").code).to eq("200")

          expect(waited.value.to_h).to include(status: :no_reply, outcome: "not_continued")
          expect(saved_session.last_turn.enqueued_id).to eq(offer_id)
        end

        it "is withdrawn when a new prompt drops the offer, and the prompt runs" do
          post_turn("something else")

          wait_for("the second turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 2 }
          expect(seen.find { |e| e[:type] == :question_cancelled }).to include(id: question[:id], reason: "dropped")
          expect(saved_session.pending_question).to be_nil
          expect(post_answer(["Continue"]).code).to eq("409")
        end

        it "is withdrawn when a typed /more answers the offer" do
          ran(JSON.parse(post_command("/more no").body)["command_id"])

          wait_for("the question to be cancelled") { events_seen.any? { |e| e[:type] == :question_cancelled } }
          expect(seen.find { |e| e[:type] == :question_cancelled }).to include(id: question[:id], reason: "answered")
          expect(engine.pending_question).to be_nil
        end

        it "lets the first of an answer and a prompt win: the answer queued first runs before the prompt" do
          expect(post_answer(["Continue"]).code).to eq("200")
          post_turn("something else")

          wait_for("the third turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 3 }
          started = seen.select { |e| e[:type] == :turn_started }
          expect(started[1]).to include(continue: true)
          expect(started[2]).to include(prompt: "something else")
          expect(continue_ran("/more yes")).to include(status: "ok")
        end

        it "is withdrawn when a reminder turn drops the offer" do
          allow(engine).to receive(:reminders_due?).and_return(true)
          @reminder_callback.call(["stretch"])

          wait_for("the second turn to complete") { events_seen.count { |e| e[:type] == :turn_completed } == 2 }
          expect(seen.find { |e| e[:type] == :question_cancelled }).to include(reason: "dropped")
          expect(engine.pending_question).to be_nil
        end

        it "gives way to a plugin's question asked meanwhile, and comes back once that is answered" do
          box = {}
          asker = Thread.new { box[:answer] = engine.open_question(question: "Which?", options: %w[A B], multi_select: false) }
          wait_for("the plugin's question") { engine.pending_question&.question == "Which?" }
          expect(events_seen.find { |e| e[:type] == :question_cancelled }).to include(id: question[:id], reason: "superseded")

          engine.answer_question(id: engine.pending_question.id, selected: ["A"])
          join!(asker, "the plugin's question")

          wait_for("the continue question again") { engine.pending_question&.kind == "continue" }
          expect(saved_session.pending_question).to have_attributes(kind: "continue")
          expect(post_answer(["Continue"], id: engine.pending_question.id).code).to eq("200")
          expect(continue_ran("/more yes")).to include(status: "ok")
        end

        it "is asked again after a continue turn that failed, once" do
          allow(backend).to receive(:complete).and_raise(Samagotchi::LLM::ServerError.new("main: HTTP 500: boom", host: "main", status: 500))
          expect(post_answer(["Continue"]).code).to eq("200")

          wait_for("the second continue question") { events_seen.count { |e| e[:type] == :question_requested } == 2 }
          loop_rounds
          expect(events_seen.count { |e| e[:type] == :question_requested }).to eq(2)
          expect(engine.pending_question).to have_attributes(kind: "continue")
          expect(saved_session.pending_question).to have_attributes(kind: "continue")
        end

        it "is asked again, the worker running on, when the continue turn fails before it begins (its save)" do
          failed = false
          allow_any_instance_of(Samagotchi::Session).to receive(:save).and_wrap_original do |original, *args, **kwargs|
            # The save run_engine_turn makes as the session goes running.
            if !failed && original.receiver.status == Samagotchi::Session::STATUS_RUNNING
              failed = true
              raise Errno::ENOSPC, "session file"
            end
            original.call(*args, **kwargs)
          end
          expect(post_answer(["Continue"], freeform: "also X").code).to eq("200")

          wait_for("the second continue question") { events_seen.count { |e| e[:type] == :question_requested } == 2 }
          expect(failed).to be(true)
          expect(@thread).to be_alive
          expect(engine.pending_question).to have_attributes(kind: "continue")
          wait_for("the continue question to be saved") { saved_session.pending_question&.kind == "continue" }
          expect(saved_session.status).to eq("idle")
          # Its line in the UIs, as an Engine turn's failure has it (no
          # turn_started before it), and its last_turn.
          failed_event = seen.find { |e| e[:type] == :turn_failed }
          expect(failed_event).to include(error_kind: :chi_error, error_class: "Errno::ENOSPC",
                                          summary: "chi error: No space left on device - session file (Errno::ENOSPC); " \
                                                   "details in samagotchi.log")
          expect(seen.map { |e| e[:type] }.last(3)).to eq(%i[turn_failed continue_offered question_requested])
          expect(saved_session.last_turn).to have_attributes(outcome: "failed", error_kind: "chi_error")
        end

        it "is asked again when the continue turn fails before it begins (the Engine's checkpoint)" do
          allow(engine).to receive(:messages_checkpoint).and_raise(IOError, "checkpoint")
          expect(post_answer(["Continue"]).code).to eq("200")

          wait_for("the second continue question") { events_seen.count { |e| e[:type] == :question_requested } == 2 }
          expect(@thread).to be_alive
          expect(engine.pending_question).to have_attributes(kind: "continue")
        end
      end
    end
  end

  describe "a resumed session under a no-default config" do
    around do |example|
      original = ENV.fetch("SAMAGOTCHI_DEFAULT_MODEL", nil)
      original_xdg = ENV["XDG_CONFIG_HOME"]
      Dir.mktmpdir("samagotchi-worker-no-default") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
        ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        example.run
      ensure
        if original.nil?
          ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        else
          ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
        end
        ENV["XDG_CONFIG_HOME"] = original_xdg
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
        FileUtils.rm_rf(tmpdir) if defined?(tmpdir)
      end
    end

    let(:tmpdir) { Dir.mktmpdir("worker-no-default") }
    let!(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "splash:some-id", working_directory: tmpdir).tap do |s|
        s.save(state_dir: tmpdir)
      end
    end
    let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }

    it "starts without raising when the session has its own model" do
      FileUtils.mkdir_p(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))
      worker = described_class.new(session_id: session.id, state_dir: tmpdir, session_dir: session_dir,
                                   idle_exit_minutes: 0.01, poll_interval: 0.1)
      thread = Thread.new { worker.run }
      thread.report_on_exception = false

      # Wait until the sidecar appears (engine is building) — main bug was
      # here — or the worker's end: on a loaded runner it can reach its
      # 0.6 s idle exit and remove the sidecar before a poll here sees it
      # (as start_worker in "#run").
      sidecar = File.join(session_dir, Samagotchi::WorkerSidecar::FILE)
      wait_for("the worker's sidecar (or its end)") { File.exist?(sidecar) || !thread.alive? }

      # Mark stopped so the worker exits (no input would keep it waiting)
      Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)

      # The point is that it starts and ends without raising (#value re-raises
      # what the thread raised): stopped, or idle-exited before the mark.
      expect(join!(thread, "the worker").value).to eq(:stopped).or eq(:idle_exit)
    end
  end
end
