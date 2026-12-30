# frozen_string_literal: true

require "fileutils"
require "securerandom"

require_relative "client_id"
require_relative "config"
require_relative "engine"
require_relative "idle_scheduler"
require_relative "prompt_warmup"
require_relative "events"
require_relative "session"
require_relative "session_inbox"
require_relative "turn_origin"
require_relative "worker_idle_exit"
require_relative "background_thread"
require_relative "degrade"
require_relative "hold_stop"
require_relative "worker_wakes"
require_relative "worker_inbound"
require_relative "worker_signals"
require_relative "worker_task_wakes"
require_relative "session_manager"
require_relative "log"
require_relative "turn_flow"
require_relative "turn_checkpoint"
require_relative "reply_for"
require_relative "continue_offer"
require_relative "iteration_limit"
require_relative "known_input"
require_relative "session_commands"
require_relative "model_profile"
require_relative "child_reports"
require_relative "child_move"
require_relative "starting_marker"
require_relative "context_absorber"
require_relative "context_candidates"
require_relative "context_poller"
require_relative "task_watch"
require_relative "tools/task_runtime"
require_relative "worker_participant_gate"
require_relative "worker_exit_claim"
require_relative "worker/leave"
require_relative "worker/wake_turns"
require_relative "worker/startup"
require_relative "worker/signal_grace"
require_relative "worker/scratch"
require_relative "worker/child_side"
require_relative "worker/command_queue"
require_relative "worker/shell_stop"
require_relative "worker/block_fixes"
require_relative "worker/senders"
require_relative "worker/mail"
require_relative "worker/turn_drain"
require_relative "worker/plugin_switches"
require_relative "worker/audiences"

module Samagotchi
  # The loop of a background session worker, once it owns the session (see
  # WorkerBoot.run_session_loop, which takes the OwnerLock around #run).
  #
  # It runs the session's Engine and Bridge, takes queued prompts from the
  # input dir one turn at a time, and returns when nobody has used it for the
  # idle-exit timeout. A failed turn is rolled back and its prompt handed back
  # (:prompt_restored), and the loop goes on. A stop marked on
  # disk exits the process; an error outside a turn marks the session and
  # exits with 1.
  #
  # The file IPC stays behind SessionInbox's functions (find_new_input_files,
  # claim_input_file, ...) and the Bridge behind #start_bridge, which specs
  # stub as seams.
  #
  # The loop sleeps on a Waker, which the Bridge wakes when it queues a turn
  # or a command, and the reminder callback when it queues one. A fallback
  # tick picks up input written by another process (the web's
  # write_turn_input fallback) and runs the stop-on-disk and idle-exit checks.
  #
  # Session commands (SessionCommands: /model, /models, !rollback, !cmd,
  # /continue) run on the loop between turns, before any queued prompt. One
  # taken while a turn runs (at an iteration boundary, or right after the
  # turn) is refused as busy.
  #
  # A TERM, HUP or INT (WorkerSignals, trapped in a spawned worker only)
  # stops the running turn as a Stop does (reason :signal), the turn's
  # work is saved as after any Stop, and the worker leaves (:signal) taking
  # no new work. A turn that hasn't ended SIGNAL_GRACE seconds after the
  # signal is cut: the session is saved as it is and the signal raised in
  # the loop's thread, as Ruby's default would (the teardown still runs).
  #
  # This file keeps the loop, the wiring and the prompt turns. Twelve
  # concerns are parts, lib/samagotchi/worker/<concern>.rb holding
  # Worker::<Concern>Part, included here (they share Worker's ivars):
  # LeavePart (exit and leave), WakeTurnsPart (the turns nobody typed),
  # StartupPart (the start-up settle), SignalGracePart (a signal's grace),
  # ScratchPart (a scratch worker whose terminal left), ChildSidePart (a
  # delegate child's rings, Verify fresh verdicts), CommandQueuePart
  # (session commands between turns), BlockFixesPart (a failed block's fix,
  # between turns), SendersPart (who a turn's input came from), MailPart
  # (peer mail) and TurnDrainPart (the mid-turn steering drain).
  class Worker
    include LeavePart
    include WakeTurnsPart
    include StartupPart
    include SignalGracePart
    include ScratchPart
    include ChildSidePart
    include CommandQueuePart
    include BlockFixesPart
    include SendersPart
    include MailPart
    include TurnDrainPart
    include PluginSwitchesPart
    include AudiencesPart

    FALLBACK_TICK_SECONDS = 5
    # A worker just started runs no wake turn for delegate reports this
    # long: a worker spawned for a message (chi send to a stopped parent)
    # gets it over the Bridge a moment after it starts, and that message's
    # turn goes first (the reports join it).
    WAKE_START_GRACE = 2.0

    # Wakes the worker loop. Whoever queues work writes it first and wakes
    # after, and #wait drains every wake before the loop looks for work: a
    # wake drained with the others was for work the loop is about to see,
    # and one that comes later stays queued for the next #wait. So no wake is
    # lost, and a burst of them costs one pass.
    class Waker
      def initialize
        @queue = Thread::Queue.new
      end

      def wake
        @queue << true
        nil
      end

      # @return [Boolean] true when woken, false when the timeout passed
      def wait(timeout)
        woken = !@queue.pop(timeout: timeout).nil?
        @queue.clear
        woken
      end
    end

    # @param idle_exit_minutes [Numeric, nil] nil: session.idle_exit_minutes
    # @param poll_interval [Numeric, nil] seconds between fallback ticks
    # @param signals [WorkerSignals, WorkerSignals::None] the process's
    #   trapped signals (WorkerBoot.run_session_loop); none by default
    # @param signal_grace [Array(Numeric, Numeric, Numeric)] the grace, the
    #   short grace and the hard exit's delay (specs shorten them)
    # @param owner_lock [OwnerLock, nil] the session's, which this process
    #   holds (WorkerBoot.run_session_loop): marked leaving as the Bridge
    #   stops, so an attach waits for the recap on leave (OwnerLock.await_release)
    def initialize(session_id:, state_dir:, session_dir:, idle_exit_minutes: nil, poll_interval: nil,
                   signals: WorkerSignals::NONE, signal_grace: [SIGNAL_GRACE, SIGNAL_SHORT_GRACE, SIGNAL_HARD_EXIT],
                   owner_lock: nil)
      @session_id = session_id
      @owner_lock = owner_lock
      @state_dir = state_dir
      @session_dir = session_dir
      @idle_exit_minutes = idle_exit_minutes
      @poll_interval = poll_interval || FALLBACK_TICK_SECONDS
      @waker = Waker.new
      @command_queue = Thread::Queue.new
      @shell_stop = ShellStop.new
      # Set as it leaves: nothing happened in the session (#discard?).
      @discard = false
      @marked_leaving = false
      # The lines the running turn's drain merged ([prompt, TurnOrigin]), for a
      # failed prompt turn to hand back; reset as each turn begins.
      @merged_this_turn = []
      # A delegate child's side (ChildRing): whether the running turn is
      # its parent's (it rings when it ends), whether that turn rang a
      # question, and whether the next turn rings whatever its origin (it
      # follows a question the parent was rung about: D10).
      @reporting_turn = false
      @asked_parent = false
      @owes_parent = false
      @initial_turn = false
      @signals = signals
      @signal_grace, @signal_short_grace, @signal_hard_exit = signal_grace
      # Set as the loop starts, and as it returns (or raises): a signal's
      # grace runs out only in between.
      @loop_started = false
      @left_loop = false
      @signal_mutex = Mutex.new
      # The exit being taken or taken (POST /exit: :exit, :delete, :restart,
      # who asked), claimed under its own lock before #exit_request's slow
      # stop-all, and what that stop-all stopped.
      @exit_claim = WorkerExitClaim.new
      @grace_expired = false
      # The running turn has ended (its end event) and its after_turn hooks
      # run: a signal's grace waits for them (#signalled).
      @turn_ending = false
    end

    # Whether the session was empty as the worker left it, so the caller
    # deletes it once the lock is free (WorkerBoot.run_session_loop
    # checks again then).
    def discard? = @discard

    # Whether this worker runs a `chi scratch` session: deleted as it leaves
    # (WorkerBoot.run_session_loop).
    def scratch? = !!@session&.scratch

    # Whether delegate reports wait that an idle parent runs a turn for
    # (#wake_state): WorkerBoot.run_session_loop starts a new worker
    # for them after this one leaves. Reports the budget or a failure held
    # back wait for the next human input instead.
    def wake_due? = wake_state == :due

    # What a new session starts on (and /model resets to); nil before #run.
    attr_reader :default_model

    # @return [Symbol] :idle_exit, :exit_requested when a client asked it
    #   to exit (Bridge POST /exit), :restart when it asked for a restart
    #   (the caller starts a new worker), :stopped when the session was stopped
    #   (chi stop), :signal when a signal stopped it (WorkerSignals),
    #   :crashed when the loop raised (the session is marked errored),
    #   :scratch_left when a scratch session's terminal is gone (the caller
    #   deletes it); WorkerBoot.run_session_loop turns it into the exit
    def run
      # The thread a signal's expired grace raises in (the main thread in a
      # worker process).
      @run_thread = Thread.current
      @signals.on_signal { |name, count| signalled(name, count) }
      # That raise lands in the loop only (#signal_grace_expired arms once
      # it started, and never after it left): the teardown always runs
      # whole, a raise already on its way waits until it is done. The start
      # and the Bridge's serve are inside the rescue and the teardown too:
      # one that raises marks the session errored, rings a delegate's
      # parent, marks the lock leaving and shuts down what the Engine
      # started, as a raise in the loop does (#teardown takes a worker built
      # halfway).
      Thread.handle_interrupt(SignalException => :never) do
        Thread.handle_interrupt(SignalException => :immediate) do
          start
          serve
          run_loop
        end
      rescue StandardError => e
        crashed(e)
      ensure
        @signal_mutex.synchronize { @left_loop = true }
        teardown
      end
    end

    # The step that stops what the user can stop (the reminders, the watched
    # tasks and the delegate children the exit ask lists). /exit's 2 uses
    # it, and the web's Stop all (with #stop_sheet_tasks).
    attr_reader :hold_stop

    # How long the lock stays held once #teardown marks it leaving (an
    # upper bound; a waiter past it reads :timeout and starts no worker):
    # the sum of the teardown's own waits. Engine#shutdown's: the idle
    # scheduler's and the warm-up's joins, the anytime commands' join and
    # the tasks' settle (one deadline, the longer), the side judgments'.
    # Bridge#stop's: its requests' grace, a relay watcher's, an audience's
    # and the acceptor's joins. ChildRing.await_wakes. What has no bound of
    # its own (a join per relay watcher and per audience past the first,
    # the services' on_stop callbacks) gets TEARDOWN_SLACK.
    # Summed at the first call, not at load: the Bridge (and chi web's
    # files it loads) stays out of a plain `require "samagotchi/worker"`
    # (spec/core_without_web_spec.rb), as #start_bridge requires it late.
    TEARDOWN_SLACK = 3.0

    def self.teardown_leave_wait
      @teardown_leave_wait ||= begin
        require_relative "bridge"
        require_relative "bridge/audience"
        [
          IdleScheduler::STOP_JOIN_SECONDS, PromptWarmup::STOP_JOIN_SECONDS,
          [Engine::SHUTDOWN_JOIN_SECONDS, Tools::TaskRuntime::SETTLE_ON_EXIT_SECONDS].max, Engine::SIDE_JUDGMENTS_JOIN_SECONDS,
          Bridge::REQUEST_GRACE_SECONDS, Bridge::RELAY_WATCHER_JOIN_SECONDS, Bridge::Audience::JOIN_SECONDS,
          Bridge::ACCEPT_JOIN_SECONDS, ChildRing::WAKE_JOIN_SECONDS, TEARDOWN_SLACK
        ].sum.to_f
      end
    end

    private

    # @return [Symbol] what #run returns
    def run_loop
      @signal_mutex.synchronize { @loop_started = true }
      # A session stopped before this worker took the lock (e.g. a stop
      # right after create) must not run its initial prompt.
      return :stopped if stopped_on_disk?
      return signal_leave if signalled?

      start_background
      loop do
        leaving = pass
        return leaving if leaving
      end
    end

    # The session, its Engine and what runs its turns, before anyone can
    # reach it.
    def start
      # A scratch worker's grace for its terminal's first stream counts from here.
      @started_at = monotonic_now
      # What this worker did with each peer message (PeerReceipts, read once).
      @peer_receipts = PeerReceipts.new(session_id: @session_id, state_dir: @state_dir, on_change: method(:peer_receipts_changed))
      # The wake turns' budget (delegate reports, attached context, peers), from
      # now; the peer wakes in a row from where the last worker left them.
      @wakes = WorkerWakes.new(grace: WAKE_START_GRACE, peer_in_a_row: @peer_receipts.peer_wakes,
                               on_peer_count: method(:save_peer_wakes))
      # This worker holds the session now (a continue's starting marker held
      # off any other until it did), and a continue that died moving
      # delegates here left its intent: finish it.
      StartingMarker.clear(@session_id, state_dir: @state_dir)
      ChildMove.adopt(@session_id, state_dir: @state_dir)
      @session = Session.load(@session_id, state_dir: @state_dir)
      # A newer chi saved it: this worker keeps the fields it doesn't know
      # but runs the session without them (docs/sessions.md).
      if @session.newer_writer?
        unknown = @session.extra_fields.keys.join(",")
        Log.warn(:worker, "newer_writer", sid: @session_id, version: VERSION, written_by: @session.written_by,
                                          unknown_fields: (unknown unless unknown.empty?))
      end
      drop_dead_question
      # The running turn, on disk at its iteration boundaries.
      @checkpoint = TurnCheckpoint.new(session: @session, state_dir: @state_dir)
      # A restart's hand-off, checked before the Engine's build (its window
      # runs from the leave) and restored into it after.
      carried = take_carried_reminders
      @engine = build_engine
      # The Engine's event log, turn state, question desk and steer cut,
      # handed to the Bridge and the collaborators (read here, not in
      # #start_bridge, whose rescue would hide a missing one).
      @event_log = @engine.event_log
      @turn_state = @engine.turn_state
      @question_desk = @engine.question_desk
      @steer_cut = @engine.steer_cut
      restore_carried_reminders(carried)
      @config_restart_unsubscribe = ConfigFile.watch_restart_settings!(process: :worker) do |message|
        @event_log.announce(type: :hook_notice, hook: "config", text: message, level: :warn, between_turns: true)
      end
      prune_tombstones
      settle_interrupted_turn
      settle_stale_status
      # Before the Bridge serves anything: a UI joining a resumed worker's
      # stream gets the session's history and status in its snapshot, not
      # an empty session until the first turn.
      @engine.session = @session
      # The bundles' panel words of an earlier run are not this run's
      # (ctx.panels): gone before the bundles' first look says them again.
      FileUtils.rm_f(File.join(@session_dir, Plugin::PanelWords::FILE))
      # May this participant act (loop thread only): a turn as it starts,
      # the drain, the mid-turn stop, the Continue.
      @participant_gate = WorkerParticipantGate.new(engine: @engine, event_log: @event_log, session: @session, session_id: @session_id,
                                                    state_dir: @state_dir, session_dir: @session_dir,
                                                    hook: Engine::PARTICIPANTS_HOOK,
                                                    # Built before the Bridge's audiences (#audiences): asked later.
                                                    audience_served: method(:participant_audience_served?))
      # Who is in the review as the worker starts: no notice for them
      # (WorkerParticipantGate#watch announces the changes from here on).
      @participant_gate.watch
      # Input already waiting in the inbox starts the next turn at once, and
      # a command queued mid-turn (/thinking, /model, /llm-context) changes
      # what it starts with: no turn-end warm-up then.
      @engine.next_turn_waiting = lambda {
        !@command_queue.empty? || SessionInbox.find_new_input_files(@session_dir).any? || wake_due? || @task_wakes.due? ||
          switch_waiting?
      }
      @turn_flow = TurnFlow.new(engine: @engine)
      # Its question's answer is queued as the matching /continue (the
      # Bridge exists by the time anyone answers).
      @continue_offer = ContinueOffer.new(engine: @engine, event_log: @event_log, turn_state: @turn_state,
                                          question_desk: @question_desk, turn_flow: @turn_flow, run_turn: method(:run_continue_engine_turn),
                                          max_iterations: method(:max_iterations),
                                          participant_refused: @participant_gate.method(:refusal),
                                          save: -> { save_or_log(:command) { save_session } },
                                          queue_command: lambda { |line, client_id:|
                                            @bridge.queue_command(line, client_id: client_id, card: true)
                                          })
      # A recap written while a continue offer waits says the turn stopped
      # unfinished (before the idle jobs start).
      @engine.recap_awaiting_continue = -> { @turn_flow.awaiting_continue? }
      # The seq of the last turn's end event: a command queued before it was
      # queued while that turn ran.
      @turn_end_seq = 0
      # The background tasks this session started and hasn't seen finish:
      # one that finishes unseen wakes the idle session (#run_task_wake).
      @task_wakes = WorkerTaskWakes.new(engine: @engine, event_log: @event_log, session: @session, wakes: @wakes, session_dir: @session_dir,
                                        awaiting_continue: -> { @turn_flow.awaiting_continue? },
                                        idle: -> { nothing_queued? && !@exit_claim.taken? },
                                        save: -> { save_or_log(:task_notes) { save_session } })
      @task_wakes.watch_saved_shells
      build_switch_wakes
      @event_log.subscribe(observer: lambda { |event|
        if Events::TURN_END.include?(event[:type])
          @turn_end_seq = event[:event_seq]
          @turn_end_type = event[:type]
          @turn_ending = true
        end
        if event[:type] == :turn_started
          @turn_id = event[:turn_id]
          @turn_ending = false
        end
        ring_question(event) if event[:type] == :question_requested
        @task_wakes.observe(event)
      })
      # This session's own delegate children's news (rings in children/).
      @child_reports = ChildReports.new(session_id: @session_id, state_dir: @state_dir,
                                        predecessor: @session.continues)
      # Its attached context's notes (ContextSources).
      @context_absorber = ContextAbsorber.new(session_id: @session_id, state_dir: @state_dir,
                                              project_root: @session.project_root, project_id: @session.project_id)
      # What comes in between turns, and how each kind is saved.
      @inbound = WorkerInbound.new(session: @session, state_dir: @state_dir, session_dir: @session_dir, engine: @engine,
                                   event_log: @event_log, turn_state: @turn_state, context_absorber: @context_absorber, wakes: @wakes,
                                   awaiting_continue: -> { @turn_flow.awaiting_continue? },
                                   stopped: -> { stopped_on_disk? },
                                   peer_registry: @engine.peer_registry, peer_receipts: @peer_receipts,
                                   mail_cap: -> { ToolOutputCut.max_chars(nil) }, cache_ttl: -> { @engine.remote_cache_ttl },
                                   queue_command: lambda { |line, client_id, after_file, enqueued_id, author: nil, refused: false|
                                     @bridge.queue_command(line, client_id: client_id, after_file: after_file,
                                                                 enqueued_id: enqueued_id, author: author, refused: refused)
                                   })
      # Notes its predecessor got after a continue that died before its
      # move, or from a writer that knew no head (ChildMove.adopt's twin).
      @inbound.adopt_notes
      @inbound.forget_private_preview
      # /model's default is the config's; the Engine started
      # on the session's model.  nil when there is no default.model.
      @default_model = ModelProfile.default_model_name
      @commands = SessionCommands.new(engine: @engine, turn_flow: @turn_flow,
                                      default_model: @default_model, registry: @engine.command_registry, running: -> { @bridge&.running_now },
                                      hand_over_shell: true,
                                      save: ->(session) { session.save(state_dir: @state_dir) })
      # Start the shared idle scheduler so the worker can trigger turns when
      # reminders are due (even with no user input).
      @engine.start_idle
    end

    # The Bridge (UIs and clients reach the worker from here on), then the
    # idle-exit policy.
    def serve
      @bridge = start_bridge(engine: @engine, event_log: @event_log, turn_state: @turn_state, question_desk: @question_desk,
                             steer_cut: @steer_cut, state_dir: @state_dir, session_id: @session_id,
                             on_input: -> { @waker.wake },
                             on_command: method(:on_command),
                             on_command_stop: @shell_stop.method(:stop),
                             command_stopping: @shell_stop.method(:stopping?),
                             on_exit_request: method(:exit_request),
                             # Decided again as it leaves (a note may still come in).
                             exit_discards: method(:empty_session?),
                             # What a stop-all /exit stopped, for its 200.
                             exit_stopped: method(:stopped_holds),
                             # chi web's Stop asks about these before TERMed-ing
                             # the worker (its own holds routes).
                             on_holds: -> { @idle_exit&.stoppable_holds(running: stop_sheet_tasks) },
                             on_holds_stop: -> { @hold_stop&.stop_all(tasks: stop_sheet_tasks) },
                             # `chi schedule tick` asks this before firing.
                             on_activity: method(:activity_snapshot),
                             audiences: audiences)
      # What failed to load and what plugins showed as they loaded, now that
      # a UI can be there (a late one gets them in the snapshot).
      @engine.announce_load_events!
      announce_session_warnings
      @idle_exit = WorkerIdleExit.new(
        engine: @engine, turn_state: @turn_state, question_desk: @question_desk, bridge: @bridge,
        timeout_minutes: @idle_exit_minutes || config_idle_exit_minutes,
        input_pending: method(:input_pending?),
        awaiting_continue: -> { @turn_flow.awaiting_continue? },
        running_tasks: -> { Tools::TaskRuntime.running_created_in(@engine.messages_checkpoint) },
        # Only when a finish would wake the session (D3): with queue its end
        # is just a note, not worth keeping the worker up for. One that
        # finished since the pass looked holds too, until the next pass
        # wakes for it (#run_task_wake).
        watched_tasks: -> { TaskWatch.mode == "wake" ? @task_wakes.watch.holding : [] },
        watched_running: method(:watched_running),
        # Never a hold (a child is its own worker), but the exit ask lists
        # them so "stop them and exit" stops them too.
        delegates: method(:live_delegates)
      )
      @hold_stop = HoldStop.new(reminder_store: @engine.reminder_store, task_watch: @task_wakes.watch,
                                delegates: method(:live_delegates), state_dir: @state_dir)
    end

    # Start the in-process Bridge transport for this worker. The bridge is
    # the single live client transport, so every worker starts it. Bridge
    # creation happens *before* the loop so the capture observer is in place
    # for the whole session; the caller stops the returned instance on exit
    # (see #run's ensure).
    #
    # @return [Samagotchi::Bridge, nil] nil when the transport failed to start
    #   (the worker degrades: turns still flow through the input-dir loop, but
    #   there is no live SSE or in-process cancel/answer).
    # @param on_input [#call, nil] called after the Bridge queues a turn
    # @param audiences [Bridge::Audiences, nil] the audiences it serves
    #   (#audiences; nil: the Bridge's empty registry)
    def start_bridge(engine:, event_log:, turn_state:, question_desk:, steer_cut:, state_dir:, session_id:, on_input: nil,
                     on_command: nil, on_command_stop: nil, on_exit_request: nil, exit_discards: nil, exit_stopped: nil,
                     on_holds: nil, on_holds_stop: nil, on_activity: nil, audiences: nil, command_stopping: nil)
      require_relative "bridge"
      Samagotchi::Bridge.new(
        engine: engine, event_log: event_log, turn_state: turn_state, question_desk: question_desk, steer_cut: steer_cut,
        state_dir: state_dir, session_id: session_id, input_format: SessionInbox::INPUT_FORMAT,
        on_input: on_input, on_command: on_command, on_exit_request: on_exit_request, exit_discards: exit_discards,
        exit_stopped: exit_stopped, on_holds: on_holds, on_holds_stop: on_holds_stop, on_activity: on_activity,
        audiences: audiences, on_command_stop: on_command_stop, command_stopping: command_stopping
      ).start
    rescue StandardError => e
      Log.error(:bridge, "start_failed", echo: "Bridge: failed to start for session #{session_id}: #{e.class}: #{e.message}", sid: session_id, error: e.class.name)
      nil
    end

    # The audiences its Bridge serves (docs/internals/audiences.md): those
    # the loaded bundles declared (chi.audience; the participant audience is
    # the participants bundle's: none without it, nor with plugins off),
    # each with core's who-fields for its role (AudienceRoles):
    # a participant's viewers are the session's active participants (a
    # ParticipantsWatch of its own, read at an ask and by an attached
    # instance; nothing for a session nobody asks about). Its code runs on
    # each instance's own thread. One that fails to register is one log
    # line and leaves the others; nil (the Bridge's empty registry) when
    # building the rest fails.
    def audiences
      require_relative "audience_roles"
      require_relative "bridge/audiences"
      require_relative "web/token"
      watch = ParticipantsWatch.new(session_id: -> { @session_id }, state_dir: -> { @state_dir })
      token = Web::Token::Source.new(Web::Token.path)
      @audience_env = AudienceRoles::Env.new(
        watch: watch, cwd: @session.working_directory,
        secrets: lambda {
          current = token.current
          [current, Web::Token.loopback_cookie(current)].compact
        },
        session_dir: -> { @session_dir },
        first_turn_id: lambda {
          @session.parent_id.to_s.empty? ? nil : ParticipantTurns.first_turn_id(@session.messages)
        }
      )
      registry = Bridge::Audiences.new
      @audience_bundles = {}
      (@engine&.audience_declarations&.all || []).each do |declaration|
        registry.register(AudienceRoles.registration(declaration, @audience_env))
        @audience_bundles[declaration.name] = declaration.bundle
      rescue StandardError => e
        Log.exception(:bridge, "audience_register_failed", e, audience: declaration.name, bundle: declaration.bundle)
      end
      @audiences = registry
      @engine.audiences_changed = method(:swap_audiences) if @engine
      registry
    rescue StandardError, LoadError => e
      Log.exception(:bridge, "audiences_failed", e)
      nil
    end

    # Whether its Bridge serves the participant audience (#audiences
    # registered the participants bundle's): WorkerParticipantGate refuses
    # every participant's turn ("unavailable") while it doesn't.
    def participant_audience_served?
      !@audiences&.fetch(Web::AudienceRef::BY_ROLE.fetch("participant")).nil?
    end

    def config_idle_exit_minutes
      Degrade.call(:config, "idle_exit_minutes_unreadable") { Samagotchi::Config.get("session.idle_exit_minutes") }
    end

    # What this worker is busy with right now, for GET /activity: the same
    # signals WorkerIdleExit#hold reads. A schedule never holds a worker up,
    # so +reminders+ and +tasks_holding+ are reported for the log but are not a
    # reason for a tick to skip a firing.
    # @return [Hash]
    def activity_snapshot
      {
        turn_running: @turn_state.running?,
        input_pending: input_pending?,
        awaiting_continue: @turn_flow.awaiting_continue?,
        open_streams: @bridge&.open_streams.to_i,
        reminders: @engine.reminder_store&.any? ? 1 : 0,
        tasks_holding: Degrade.call(:worker, "activity_tasks_unreadable") { @task_wakes&.watch&.holding&.size.to_i }
      }
    end

    # What runs beside the loop until it leaves.
    def start_background
      # Plugins' slow setup (chi.init: an MCP server's first start), in
      # the background, shown by the UIs; a turn waits only for the ones
      # that bring tools.
      @engine.start_init_tasks!
      # Toolkit suggestion's on mode: System 1's question, asked once with a
      # stand-in prompt so its prefix is cached before the first prompt.
      @engine.warm_toolkit_suggestion!
      # Attached context's commands, in the background; a new text wakes
      # the loop to absorb it. Not activity: the idle exit stops it.
      @context_poller = ContextPoller.new(session_id: @session_id, state_dir: @state_dir,
                                          project_root: @session.project_root, project_id: @session.project_id,
                                          cwd: @session.working_directory, on_change: -> { @waker.wake }).start
      @scratch_watch = start_scratch_watch if @session.scratch
    end

    # One pass of the loop: the first work found runs (queued commands, a
    # context wake turn, the first prompt, the queued input files) and the
    # next pass looks again; with none, #idle_pass.
    # @return [Symbol, nil] what #run returns as the worker leaves, nil to go on
    def pass
      # A signalled worker takes no new work.
      return signal_leave if signalled?

      # Check if the session was externally marked as stopped. Not
      # stopped_on_disk?, which reads a vanished file as "not stopped":
      # a session file deleted under a running worker crashes it here
      # instead of being saved back by its next turn.
      return :stopped if Session.load(@session_id, state_dir: @state_dir).status == Session::STATUS_STOPPED

      # Commands queued before a prompt run first (a /continue sent
      # before a new prompt still answers the offer).
      return if run_queued_commands

      apply_block_fixes
      # Between turns, so the next turn (the first one too) sees them.
      # A change that asks to wake may start a turn here (C4), but not
      # ahead of an exit or restart a client asked for: it is a note then.
      @inbound.absorb_notes
      absorb_fresh_verdicts
      return if absorb_mail(hold: pass_hold)
      return if absorb_context(wake: nothing_queued? && !@exit_claim.taken?)

      if (prompt = @inbound.take_initial_prompt)
        run_initial_prompt(prompt) unless @inbound.initial_command?(prompt)
        return
      end

      # A participant's input waits while the owner's Continue offer
      # stands (#run_input_files): with only theirs, the loop idles.
      input_files = SessionInbox.find_new_input_files(@session_dir).reject { |file| held_for_offer?(file) }
      return idle_pass if input_files.empty?
      # A command queued since the look above, before these prompts were
      # written (an answer's /continue yes, then a prompt), still runs
      # first; the next pass takes the prompts.
      return if run_queued_commands

      run_input_files(input_files)
    end

    # Nothing queued: a delegate wake turn, a task finish wake turn or a due
    # reminder runs, else the worker leaves when the idle exit or a client's
    # exit is due, else it sleeps until woken or the fallback tick.
    # @return [Symbol, nil] as #pass
    def idle_pass
      return if run_wake_turn
      return if run_task_wake
      return if run_switch_wake
      return if run_due_reminders
      return left(:scratch_left) if scratch_unattended? && !@turn_state.running? && leave_scratch
      return left(:idle_exit) if @idle_exit.due? && leave_idle

      leaving = @exit_claim.taken? && leave_on_request
      return left(leaving) if leaving

      expire_peer_waits
      @participant_gate.watch
      # Its audiences' gone viewers are detached here; an ask attaches, and
      # mid-turn an instance's own thread detaches (docs/internals/audiences.md).
      @bridge&.audiences_tick
      @task_wakes.mark_work
      @waker.wait(idle_wait)
      nil
    end

    # A participant's input file is held (left in the inbox, still queued
    # and counted as theirs) while the owner's Continue offer stands: the
    # offer is the owner's to answer (continue, stop, or a turn of their
    # own, which drops it), never dropped by a participant's turn. Once
    # one is held, the batch's later participant files wait with it, and
    # the batch ends after the next turn that runs: the next pass takes
    # the held ones in order (each checked against participants.json and
    # the cap as it starts, #run_prompt).
    # @return [nil]
    def run_input_files(input_files)
      held = false
      input_files.sort.each do |input_file|
        # A stop (or a signal) between two queued turns leaves the rest queued.
        break if signalled? || stopped_on_disk?

        # Commands that came before this file (D1: a queued /model X sent
        # before this prompt, a command an earlier file carried) run first.
        run_queued_commands
        apply_block_fixes
        @inbound.absorb_notes
        if held ? SessionInbox.participant_input?(input_file) : held_for_offer?(input_file)
          held = true
          next
        end
        run_input_file(input_file)
        break if held
      end
      nil
    end

    # An error outside a turn: the session is marked errored.
    # @return [Symbol] :crashed
    def crashed(error)
      # Its stderr is /dev/null: the log is the only trace of why.
      Log.exception(:worker, "crashed", error)
      # Not for a session deleted under it: the write would make its folder again.
      if @session && !@inbound&.initial_prompt_over? && Session.exist?(@session_id, state_dir: @state_dir)
        WorkerInbound.requeue_initial_prompt(@session, @session_dir)
      end
      Session.mark_error(@session_id, reason: error.message, state_dir: @state_dir)
      # A delegate's parent hears of it (best effort).
      ChildRing.ring(@session, why: "crash", state_dir: @state_dir) if @session
      :crashed
    end

    # Worker.teardown_leave_wait, for the parts (LeavePart#stop_bridge_after).
    def teardown_leave_wait = self.class.teardown_leave_wait

    # The anytime commands finish and the plugins' services stop (a
    # server process), whatever the way out; the Bridge last, so a
    # command's command_ran still reaches its UI on a crash. A
    # step-limit question stays in the file (a save here would write
    # over a stop's status): with no live worker the lists don't read
    # it as waiting, and the next worker drops it (drop_dead_question).
    # The context poller first: a command it runs goes before the Engine.
    # Before the Engine's shutdown, with the event log held, the lock is
    # marked leaving and the Bridge's intake closes (#close_intake_leaving,
    # after a leave's only the lock's budget grows): no request starts an anytime command or a
    # private run (or an init task) after Engine#shutdown took the threads
    # it joins, a command queued meanwhile is dropped with the others, and
    # a client that finds the port shut reads Leaving, never Live. A raise
    # there is logged: the shutdown and the Bridge's stop still run.
    def teardown
      @scratch_watch&.kill
      @config_restart_unsubscribe&.call
      @context_poller&.stop
      close_intake_for_teardown
      drop_queued_commands
      @task_wakes&.mark_work
      @engine&.shutdown
      @bridge&.stop
      # The process exits next: a parent wake it rang for (a crash's
      # ring comes just above) must spawn the parent's worker first.
      ChildRing.await_wakes
      BackgroundThread.log_left(:worker)
    end

    # A start that raised before the Engine was built has no event log: the
    # lock is marked all the same (no Bridge, no request to hold off).
    def close_intake_for_teardown
      return close_intake_leaving(wait: teardown_leave_wait) unless @event_log

      @event_log.synchronize { close_intake_leaving(wait: teardown_leave_wait) }
    rescue StandardError => e
      Log.warn(:worker, "close_intake_failed", error: e.class.name, msg: e.message)
    end

    def build_engine
      waker = @waker
      engine = nil
      engine = Samagotchi::Engine.new(
        model_name: @session.model_name,
        # `chi scratch`: no memory_write, no delegates, approvals in memory.
        scratch: @session.scratch,
        model_typed: @session.model_typed,
        # The session's --memory and --mute lists: the same prompt on every
        # (re)spawn.
        memories: @session.preloaded_memory_names,
        muted_memories: @session.muted_memory_names,
        # The bundles on demand it started without, less those brought in.
        bundles: SessionBundles.of(@session),
        appended_prompt_files: @session.appended_prompt_files,
        # The finish wake reports a task the model leaves running: the tool
        # descriptions say so, fixed for this worker (a stable prompt prefix).
        task_finish_notes: TaskWatch.mode != "off",
        reminders: {
          callback: lambda { |due_names|
            # A reminder is due: the loop runs a reminder turn for it once
            # nothing else is queued (#run_due_reminders).
            engine.note_due_reminders(due_names)
            waker.wake
          }
        }
      )
      # The attached TUI and the web answer approvals; with none attached
      # one waits, like ask_user_question.
      engine.interface = :worker
      # A pair turn stops mid-turn at its participant's cap.
      engine.participant_stop = ->(author) { @participant_gate.turn_stop(author) }
      # A block fix's result wakes the loop, which applies it between turns.
      engine.block_fix_ready = -> { waker.wake }
      engine.guardrail_state_dir = @state_dir if @state_dir
      engine.session_state_dir = @state_dir if @state_dir
      engine
    end

    # The attached context's notes (WorkerInbound#absorb_context), and the
    # context wake turn one may start. A failure to read or write them (or
    # in that turn) is logged: the next pass tries again.
    # @return [Boolean] whether a wake turn ran
    def absorb_context(before_turn: false, owner_turn: false, wake: false)
      context_wake = @inbound.absorb_context(before_turn: before_turn, owner_turn: owner_turn, wake: wake)
      return false unless context_wake

      run_context_wake_turn(context_wake)
      true
    rescue SystemCallError, IOError => e
      Log.exception(:worker, "context_failed", e)
      false
    end

    def run_input_file(input_file)
      @inbound.take_input(input_file) { |prompt| run_prompt(prompt) }
    end

    # @param prompt [WorkerInbound::Prompt]
    def run_prompt(prompt)
      origin = fresh_origin(prompt.origin)
      # A participant's turn queued before their link ended or their cap was
      # reached doesn't start (chi web refuses new ones; this is the
      # worker's check).
      if (reason = @participant_gate.refusal(origin.author))
        return @participant_gate.refuse(origin, reason)
      end

      visitor = Visitor.of?(origin.client_id, @session)
      return refuse_visitor(origin) if visitor && !count_visitor

      # A candidate the prompt mentions is attached and fetched first, so
      # the absorb below brings its note into this turn.
      # Not for a visitor's prompt: only the owner's attaches (OwnerPrompt).
      unless visitor
        ContextCandidates.before_turn(session: @session, prompt: prompt.text, author: origin.author, state_dir: @state_dir,
                                      cancelled: -> { stopped_on_disk? })
      end
      # A first turn sees the context attached before it, and any turn the
      # background tasks that finished since the last look.
      absorb_context(before_turn: true, owner_turn: origin.owner?)
      absorb_mail(hold: :before_turn)
      @task_wakes.absorb
      @switch_wakes&.absorb
      user_input(origin.client_id)
      @continue_offer.drop(origin)
      @turn_flow.before_prompt_turn
      # A visitor's opener is saved with its sender, which gives it its
      # header line (Steer::OPENER_HEADERS); the driver's and the owner's
      # keep their bytes.
      source = visitor ? { opener_source: origin.client_id } : {}
      run_engine_turn(prompt.text, taken: KnownInput.digest(prompt.text, images: prompt.images, anchors: prompt.anchors),
                                   origin: origin, max_iterations: max_iterations(prompt.no_interrupt),
                                   images: prompt.images, **source, **prompt.anchors.kwargs) do |result, error|
        if error
          # The Engine announced :turn_failed (with the error's one line).
          restore_failed_turn([[prompt.text, origin, prompt.images, prompt.anchors], *@merged_this_turn], error: error)
        else
          @continue_offer.after_turn(result, no_interrupt: prompt.no_interrupt)
        end
      end
      @participant_gate.refusal(origin.author)
    end

    # +origin+ as this session's turns run it: a participant's Verify fresh
    # child's are all theirs (VerifyFreshOrigin#origin_for).
    def fresh_origin(origin)
      fresh = @session&.verify_fresh
      fresh ? fresh.origin_for(origin) : TurnOrigin.of(origin)
    end

    def max_iterations(no_interrupt) = IterationLimit.for(no_interrupt: no_interrupt)

    # One Engine turn, the same for a prompt, a reminder and a continue:
    # the session shows as running to readers of the file (the web's
    # session list; the Engine resets it to idle when it ends), commands
    # queued while it ran are refused, then the caller's block takes the
    # result (or the error the Engine announced as :turn_failed), the
    # answer goes to the output file and the session is saved.
    # A failure before the Engine's turn began (this save, say) goes to the
    # block too: the session idle again, its :turn_failed announced
    # (Engine#fail_turn_not_begun, no :turn_started before it) and logged.
    # @param taken [String, nil] its input's digest: once the turn is saved,
    #   that input never runs again (KnownInput)
    # @yieldparam result [Object, nil] Engine#run_turn's, nil on a failure
    # @yieldparam error [StandardError, nil]
    def run_engine_turn(prompt, taken: nil, **turn_args)
      # Every kind of turn merges steering (a reminder turn too, which may be
      # a fresh worker's first), so the list is this turn's from the start.
      @merged_this_turn = []
      origin = fresh_origin(turn_args[:origin])
      # Settled here: the checkpoint's prompt carries it from the start.
      turn_args = turn_args.merge(origin: origin, id: turn_args[:id] || SecureRandom.uuid)
      # The id its drain's merge records name (SessionInbox.mark_merged).
      @turn_enqueued_id = origin.enqueued_id
      verdicts_before = @session.verdicts.size
      @reporting_turn = reports_to_parent?(origin)
      # Who wrote the running turn (a participant's author, nil for the
      # owner's): its drain merges only their own lines (#pending_input_drain).
      @turn_author = origin.participant_author
      restores = @turn_flow.restores
      begin
        # An error from here on ends this turn as failed: it is recorded, and
        # a crash later doesn't bring its message back (WorkerInbound#take_input,
        # #crashed).
        @inbound.turn_began!(first: @initial_turn)
        peer_turn_started(turn_args[:id])
        @checkpoint.begin_turn(prompt: prompt, turn_id: turn_args[:id], enqueued_id: origin.enqueued_id, author: turn_author_fields(origin),
                               source: turn_args[:opener_source], client_id: origin.client_id,
                               reply: ReplyFor.opener_fields(@session.messages, turn_args[:reply_for]))
        @session.status = Session::STATUS_RUNNING
        # A continue that moved this session to the chain's new link wrote
        # the new parent beside it (Session::PARENT_FILE): this turn's
        # status, its rings and every save from here on say so.
        @session.parent_id = Session.parent_override(@session_id, state_dir: @state_dir) || @session.parent_id
        save_session
        KnownInput.mark_taken(@session_dir, origin.enqueued_id, kind: KnownInput::TURN, digest: taken) if taken
        result = @engine.run_turn(@session, prompt, pending_input: pending_input_drain, input_waiting: method(:input_waiting?),
                                                    **turn_args)
      rescue StandardError => e
        error = e
        # Still running: no turn of the Engine's ended (it never began).
        # It ends here, failed, as an Engine turn would record it: a wait
        # (ReplyWait) tells a turn's end by last_turn.
        # The UIs get its :turn_failed (the line a failed turn shows) and
        # the log where it raised.
        if @session.status == Session::STATUS_RUNNING
          @engine.fail_turn_not_begun(@session, e, origin: origin, turn_id: turn_args[:id])
          Log.exception(:worker, "turn_not_begun", e)
        end
      ensure
        # Ended (or never begun): the saves write the session's own messages.
        @checkpoint.end_turn
        refuse_queued_commands
      end
      tail_done = false
      settle_peer_turn(turn_args[:id], result, error) { yield result, error }
      response = result&.output
      # A turn that ran out of iterations and asks whether to continue left
      # no reply: its text is what came before its last tool calls, and a
      # wait (chi send --wait) gets the question instead.
      unless response.nil? || response.strip.empty? || @continue_offer.awaiting?
        save_or_log(:output) { SessionInbox.write_output(@session_dir, response, enqueued_id: origin.enqueued_id) }
      end
      save_or_log(:turn) { save_session }
      # The reports the turn merged were read unless its end took the turn
      # back out of the conversation (TurnFlow restored a checkpoint: a
      # failed prompt or wake turn that got nowhere, a canceled continue
      # turn). A failed turn whose work stayed, and a reminder or continue
      # turn that failed (kept with its failed note), read them.
      settle_child_reports(rolled_back: @turn_flow.restores != restores || merges_lost?(error))
      ring_parent_after_turn
      forward_fresh_verdicts(verdicts_before)
      tail_done = true
    ensure
      # The agent's approved switches (PluginSwitchesPart): run at a turn's
      # end, dropped (their holds released) when the turn or its end raised.
      run_waiting_switches(result, tail_done ? error : (error || :aborted))
    end

    # WorkerInbound.save_or_log: a failed save between turns is logged.
    def save_or_log(at, &) = WorkerInbound.save_or_log(at, &)

    # Back to the conversation before the failed turn (so
    # failed prompts don't pile up as consecutive user messages), and each
    # prompt it took (its own and any merged into it) goes back to its
    # sender, who can send it again. The rollback and the announcements are
    # one step of the event log: a snapshot shows the failed turn's messages
    # or the restored ones, never the one without the other. A turn that
    # got somewhere stays instead (TurnFlow#prompt_turn_failed), with the
    # prompts it took: nothing goes back.
    # @param prompts [Array<Array(String, TurnOrigin|nil, Array|nil, TurnAnchors|nil)>]
    #   [prompt, origin, images, anchors] (a web client gets its image chips
    #   back, a Verify turn's claim, so sending it again still records a
    #   verdict, and a Revise turn's draft, so it still stacks)
    # @param error [Exception, nil] what failed: its one line stays in the
    #   conversation as a turn note
    # Not saved here: run_engine_turn saves after its block.
    def restore_failed_turn(prompts, error: nil)
      @event_log.synchronize do
        next if @turn_flow.prompt_turn_failed(error: error) == :kept

        prompts.each do |prompt, origin, images, anchors|
          KnownInput.mark_restored(@session_dir, origin.enqueued_id)
          restored = { type: :prompt_restored, prompt: prompt, origin: origin.wire }
          restored[:images] = images unless Array(images).empty?
          restored.merge!(anchors.to_h) if anchors
          @event_log.announce(restored)
        end
      end
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def stopped_on_disk?
      SessionManager.stopped_on_disk?(@session_id, state_dir: @state_dir)
    end

    # Save the session, a stopped one too: a stop is the marker file
    # (Session.mark_stopped), which every load reads over the saved status,
    # so this save can't hide it, and the turn the stop canceled is kept.
    # Session#save serializes it with every other save of @session (Bridge
    # threads, the turn's checkpoints, a signal's thread).
    def save_session
      @session.save(state_dir: @state_dir)
    end
  end
end
