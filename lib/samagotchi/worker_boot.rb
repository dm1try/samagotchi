# frozen_string_literal: true

require_relative "session_manager"
require_relative "session_transition"

module Samagotchi
  # WorkerBoot: the worker process, from the entry the boot string names
  # (WorkerBoot.run_session_loop) to what it does as it leaves (CROSS-VERSION
  # CONTRACT: spec/worker_contract_spec.rb). It takes the session's OwnerLock,
  # leaves the spawner's process tree, installs the signals and the project
  # env, and runs the Worker (worker.rb loads only then, after the lock). Calls
  # SessionManager's resume_session, discardable? and delete_session; the env
  # keys it reads are SessionManager's, which the spawner sets.
  module WorkerBoot
    class << self
      # Run the session loop inside the forked process: the worker's main,
      # which the boot string names directly.
      #
      # Every worker starts its per-session Bridge (the single live client
      # transport) on a port bound to 127.0.0.1 before the loop and stops it on
      # exit. If the bridge fails to start the worker degrades: turns still flow
      # through the input-dir loop, but there is no live SSE or in-process
      # cancel/answer.
      #
      # The worker first takes the session's OwnerLock; when another owner holds
      # it (a racing resume spawned two workers, or the TUI has the session) it
      # exits quietly. A storage migration's hold is waited for (#owner_lock_for).
      #
      # A worker nobody uses returns once session.idle_exit_minutes have passed
      # (see WorkerIdleExit), and one a client asked to exit (Bridge POST /exit)
      # returns as soon as nothing keeps it. The next send wakes a new one.
      # @param idle_exit_minutes [Numeric, nil] nil: session.idle_exit_minutes
      # @param poll_interval [Numeric, nil] seconds between the loop's fallback
      #   ticks (nil: Worker::FALLBACK_TICK_SECONDS); queued turns wake it at once
      # A stopped session's worker exits 0 (a signalled one too) and a
      # crashed one 1, there.
      # @return [Symbol] :idle_exit, :exit_requested, :restart or :scratch_left
      def run_session_loop(session_id, state_dir: nil, owner_wait: OwnerLock::DEFAULT_WAIT,
                           idle_exit_minutes: nil, poll_interval: nil)
        # A worker inherits chi's locale (LC_ALL=C too): read files as UTF-8.
        Utf8Default.apply!
        sd = state_dir || Session.default_state_dir
        # The spawner passed the file and level through ENV; a worker's stderr
        # is /dev/null, so warnings only reach the file.
        Log.configure(stderr: false)
        Log.session_id = session_id
        session_dir = Session.session_dir(session_id, state_dir: sd)
        # Read (and taken out of ENV, so nothing the worker runs inherits it)
        # before anything else: set by spawn_options for a spawned worker.
        spawned = ENV.delete(SessionManager::WORKER_PROCESS_ENV) == "1"
        # Out of the spawner's process tree before the lock (it records this
        # process's pid) and before any thread starts.
        detach_from_spawner(session_dir) if ENV.delete(SessionManager::WORKER_DETACH_ENV) == "1"
        # Kept in a module ivar so the lock's File lives as long as the worker.
        @owner_lock = owner_lock_for(session_dir, owner_wait)
        exit(0) unless @owner_lock
        # Set by the boot string when the newest installed chi didn't load.
        fallback = ENV.delete(SessionManager::BOOT_FALLBACK_ENV)
        Log.info(:worker, "start", cwd: Dir.pwd, version: VERSION)
        Log.warn(:worker, "boot_fallback", version: VERSION, error: fallback) if fallback
        # Tools follow the project (its `mise env`, computed once per worker;
        # this process's ENV is left as it is); never in a loop run in-process.
        apply_project_env(session_id, state_dir: sd) if spawned
        # A spawned worker stops its turn on TERM/HUP/INT and saves it; a
        # loop run in-process (specs) traps nothing.
        signals = spawned ? WorkerSignals.new.install! : WorkerSignals::NONE
        # Only now, after the detach and the lock: the Engine and all it loads.
        require_relative "worker"
        worker = Worker.new(session_id: session_id, state_dir: sd, session_dir: session_dir,
                            idle_exit_minutes: idle_exit_minutes, poll_interval: poll_interval, signals: signals,
                            owner_lock: @owner_lock)
        result = begin
          # Logged while the lock is held and the signals are trapped: no TERM
          # cuts the record off, and the next worker's start comes after it.
          worker.run.tap { |reason| Log.info(:worker, "stop", reason: reason) }
        rescue StandardError, ScriptError => e
          # The worker's stderr is /dev/null: the log is the only trace.
          Log.exception(:worker, "crashed", e)
          raise
        ensure
          @owner_lock.release
          # A signal from here on ends the process as Ruby's default does.
          signals.restore!
        end
        # A scratch session goes with its worker however it leaves (its
        # terminal deletes it too, whichever comes first); nothing resumes it.
        if worker.scratch?
          delete_left_scratch(session_id, state_dir: sd)
          exit(result == :crashed ? 1 : 0) if %i[stopped signal crashed].include?(result)
          return result
        end
        # A stopped session is left as it is: no resume for input that came
        # in, no discard. One whose worker a signal stopped isn't discarded
        # either; input that came in (queued behind the turn it stopped)
        # wakes a new worker, as after an idle exit.
        exit(0) if result == :stopped
        if result == :signal
          respawn(session_id, state_dir: sd, session_dir: session_dir, result: result) unless SessionInbox.find_new_input_files(session_dir).empty?
          exit(0)
        end
        exit(1) if result == :crashed
        # Only after the release: a writer that still saw this worker as the
        # owner may have queued input since the last check. Either it finds no
        # owner after its write and wakes one, or this finds its input.
        # A restart starts its successor here, on the newest chi installed
        # (worker_command), once this one's lock is free.
        # Delegate reports that rang while it left wake one too.
        if result == :restart ||
           (%i[idle_exit exit_requested].include?(result) &&
            (!SessionInbox.find_new_input_files(session_dir).empty? || worker.wake_due?))
          respawn(session_id, state_dir: sd, session_dir: session_dir, result: result)
        elsif worker.discard?
          discard_left_session(session_id, state_dir: sd, default_model: worker.default_model)
        end
        result
      end

      # Start this session's next worker as this one leaves (+result+), on
      # the session inbox's leave row (InboxDelivery::WakePolicy), read on a
      # fresh WorkerPresence now the lock is free: a stop that landed as it
      # left wins for every way out (resume_session would clear it; a
      # restart's reminders go with it), and a worker that took the session
      # since, or one being started, gets no second one. What waits (input,
      # rings) stays on disk for the next start. A storage migration holding
      # the lock is waited for (WorkerPresence.settled), not read as an owner.
      private def respawn(session_id, state_dir:, session_dir:, result:)
        decided = InboxDelivery::WakePolicy.for(:leave).decide(WorkerPresence.settled(session_id, state_dir: state_dir))
        return SessionManager.resume_session(session_id, state_dir: state_dir) if decided == :start

        ReminderCarry.remove(session_dir) if result == :restart && decided == :stopped
        Log.info(:worker, result == :restart ? "restart_dropped" : "respawn_dropped", why: decided, reason: result)
      end

      # The session's OwnerLock, taken within +wait+ seconds; held then by a
      # storage migration (OwnerLock::MIGRATING, converting the session's
      # file), waited for up to MIGRATING_WAIT more: a worker started
      # meanwhile (a ring's wake, a respawn) runs after it, never exits.
      # @return [OwnerLock, nil] nil when another owner holds it
      private def owner_lock_for(session_dir, wait)
        lock = OwnerLock.acquire(session_dir, kind: "worker", wait: wait)
        return lock if lock

        owner = OwnerLock.owner(session_dir)
        return nil if owner && !owner.migrating?

        OwnerLock.acquire(session_dir, kind: "worker", wait: OwnerLock::MIGRATING_WAIT)
      end

      # A spawned worker leaves its spawner's process tree: a killer that
      # walks the tree by parent pid (a terminal closing, a tool's teardown
      # of a `chi send --wait` it ran in the background) no longer reaches it.
      # This process (the spawner's child, which its Process.detach waits on)
      # forks the worker, which starts a session of its own (setsid: no
      # controlling terminal, no SIGHUP from one) and returns to run the loop;
      # this one waits until the worker holds the session's OwnerLock, or has
      # exited, or WORKER_START_GRACE passed, and exits: this process (the
      # pid the session's starting marker names, StartingMarker) lives
      # exactly while the worker starts (WorkerPresence#starting?). The
      # worker is reparented to init (launchd), which reaps it.
      private def detach_from_spawner(session_dir)
        worker = Process.fork
        unless worker
          Process.setsid
          return
        end

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SessionManager::WORKER_START_GRACE
        until Process.waitpid(worker, Process::WNOHANG) || OwnerLock.owner(session_dir)&.pid == worker ||
              Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep(OwnerLock::RETRY_INTERVAL)
        end
        Process.exit!(0)
      end

      # Delete a scratch session its worker left (its terminal gone:
      # Worker#leave_scratch, or any other way out), now the lock is free.
      # Its terminal may have deleted it first. Held by a transition or a
      # send now (#unheld), it stays: the retention sweep takes a leftover
      # scratch session.
      private def delete_left_scratch(session_id, state_dir:)
        policy = SessionManager::RunningTasks::Policy.stop(by: "scratch")
        unheld(session_id, state_dir) { SessionManager.delete_session(session_id, state_dir: state_dir, running_tasks: policy) }
        Log.info(:worker, "scratch_deleted", sid: session_id)
      rescue SessionManager::DeleteRefused, SessionTransition::Busy, ArgumentError, SystemCallError => e
        Log.info(:worker, "scratch_kept", sid: session_id, error: e.class.name, msg: e.message)
      ensure
        SessionManager::RunningTasks.log_automatic!(policy) if policy
      end

      # Delete a session its worker left empty. Checked again now the lock is
      # free, and once more under the deleting lock (delete_session's
      # still:): a note or input may have come in since the worker looked
      # (one that went in before the lock keeps the session), and a worker
      # woken meanwhile owns it (delete_session refuses). A delivery during
      # the deleting lock is refused (DeliverResult::DELETING, its file taken
      # back), one after removal finds no session. One holding its
      # transition lock now (#unheld: a send's shared hold, a continue or a
      # delete) keeps it.
      private def discard_left_session(session_id, state_dir:, default_model:)
        empty = -> { SessionManager.discardable?(session_id, state_dir: state_dir, default_model: default_model) }
        return unless empty.call

        unheld(session_id, state_dir) do
          SessionManager.delete_session(session_id, state_dir: state_dir, purge_runs: false, still: empty)
        end
        Log.info(:worker, "discarded_empty", sid: session_id)
      rescue SessionManager::DeleteRefused, SessionManager::OwnedByTUI, SessionTransition::Busy, ArgumentError,
             SystemCallError => e
        Log.info(:worker, "kept_session", sid: session_id, error: e.class.name, msg: e.message)
      end

      # The block under +session_id+'s transition lock held exclusively
      # (kind :delete, one try), taken after this worker let go of its
      # owner lock (transition before owner): a send, a continue or a
      # delete holding it now raises SessionTransition::Busy, and the
      # session stays. A session already gone takes no lock (its folder is
      # not made again): the delete says so.
      private def unheld(session_id, state_dir, &)
        on_disk = File.exist?(Session.session_file(session_id, state_dir: state_dir)) ||
                  Dir.exist?(Session.session_dir(session_id, state_dir: state_dir))
        return yield unless on_disk && Session.valid_id?(session_id)

        SessionTransition.exclusive([session_id], kind: :delete, state_dir: state_dir, deadline: 0, &)
      end

      # The tools' ProjectEnv for the session's folder (its working_directory;
      # spawn_options chdirs there unless it is gone), installed for this
      # process's tool spawns. Never fatal: a worker without it still runs.
      private def apply_project_env(session_id, state_dir:)
        session = Session.summary_from_file(Session.session_file(session_id, state_dir: state_dir))
        dir = session&.working_directory.to_s
        overlay = ProjectEnv.install!(ProjectEnv.compute(dir))
        Log.info(:worker, "project_env_applied", dir: dir, ruby: overlay.ruby) if overlay.applied
      rescue StandardError => e
        Log.warn(:worker, "project_env", reason: "error", error: e.class.name, msg: e.message)
      end
    end
  end
end
