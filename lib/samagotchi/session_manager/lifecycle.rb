# frozen_string_literal: true

require_relative "../worker_idle_exit"
require_relative "../bridge_client"
require_relative "../chi_invocation"
require_relative "../client_id"
require_relative "../log"
require_relative "../owner_lock"
require_relative "../process_group"
require_relative "../reminder_carry"
require_relative "../session"
require_relative "../session_inbox"
require_relative "../session_lifecycle"
require_relative "../session_transition"
require_relative "../worker_link"
require_relative "running_tasks"

module Samagotchi
  class SessionManager
    # A restart that can't happen now. reason: :not_running (no live worker:
    # the next prompt starts one on the newest chi anyway), :unsupported (a
    # worker from before restarts, running +version+: stop it instead), a
    # WorkerIdleExit#hold_for_restart hold (:turn_running, :reminders, ...),
    # :fallback_held (disk-visible work blocks an unresponsive-worker restart),
    # :stopped (its worker, +pid+, is SIGSTOPped: neither the ask nor a TERM
    # reaches it until it is continued), :stop_marked (the session is stopped,
    # or being stopped: `chi sessions stop`, no successor would come; only an
    # agent's restart or chi web's after an update: a person's starts it
    # again), :still_stopping (a person's restart waited STOP_WAIT for a
    # stopping worker to leave),
    # :deleting (a deleter holds the lock: the session is going), or
    # :failed (the worker answered something else or didn't release).
    class RestartRefused < StandardError
      attr_reader :session_id, :reason, :version, :holds, :pid

      def initialize(session_id, reason, version: nil, holds: [], pid: nil, via: ChiInvocation::HERE)
        @session_id = session_id
        @reason = reason.to_sym
        @version = version
        @holds = Array(holds).map(&:to_sym).freeze
        @pid = pid
        super(RestartRefused.words(session_id, @reason, version, @holds, pid: pid, via: via))
      end

      HOLDS = {
        starting: "its worker is still starting",
        turn_running: "a turn is running",
        input_queued: "a prompt is queued",
        continue_offered: "the step-limit question waits for an answer",
        question_pending: "a question or approval waits for an answer",
        # Only a worker from before ReminderCarry still holds a restart for its reminders.
        reminders: "it has reminders, which its worker's older chi can't carry over a restart",
        command_running: "a /btw (or another command) is still running",
        relays_open: "a delegate's approval relayed here is open or just answered",
        background_tasks: RunningTasks::LEAD,
        scratch: "a chi scratch session's worker ends with its terminal"
      }.merge(WorkerIdleExit::LEAVING_WORDS).freeze

      # What the CLI and the web say.
      def self.words(session_id, reason, version = nil, holds = [], pid: nil, via: ChiInvocation::HERE)
        stop = via.command("sessions stop #{session_id}")
        case reason
        when :stopped
          where = via.remote? ? " on #{via.remote}" : ""
          "session #{session_id}'s worker#{" (pid #{pid})" if pid} is stopped (SIGSTOP or Ctrl-Z) and can't take " \
            "a restart: continue it#{" with `kill -CONT #{pid}`" if pid}#{where}, then restart again"
        when :stop_marked
          "session #{session_id} can't restart: #{DeliverResult::STOPPED["detail"]} (on the newest chi)"
        when :still_stopping
          "session #{session_id} is still stopping; restart it again in a moment"
        when :deleting
          "session #{session_id} can't restart: #{DeliverResult::DELETING["detail"]}"
        when :not_running
          "session #{session_id} has no running worker; the next prompt starts one on the newest chi"
        when :unsupported
          "session #{session_id}'s worker runs chi #{version || "(older)"}, which can't restart: " \
            "#{stop}, then any prompt starts it on the newest chi"
        when :fallback_held
          why = holds.map { |hold| HOLDS.fetch(hold, hold.to_s.tr("_", " ")) }.join("; ")
          "session #{session_id} has disk-visible work that a restart might lose#{": #{why}" unless why.empty?}; " \
            "run `#{stop}`, then any prompt starts it on the newest chi"
        when :failed then "session #{session_id}'s worker didn't take the restart"
        else "not now: #{HOLDS.fetch(reason, reason.to_s.tr("_", " "))}"
        end
      end

      # What the caller adds after the words, by who reads them: a stop
      # marked's way back ("start it yourself: …" to a person, "ask your
      # user to start it: …" to an agent, whose own chi -p --resume would
      # run as a terminal and un-stop it); nil for the other reasons.
      def self.next_step(reason, session_id, agent:, via: ChiInvocation::HERE)
        return nil unless reason == :stop_marked

        "#{agent ? "ask your user to start it" : "start it yourself"}: #{via.start_stopped(session_id)}"
      end

      # The words and, after them, #next_step.
      def words_for(agent:, via: ChiInvocation::HERE)
        [message, RestartRefused.next_step(reason, session_id, agent: agent, via: via)].compact.join("; ")
      end
    end

    # What a restart did: the worker's version before and after (nil when
    # the new worker hadn't published its Bridge within the wait);
    # was_stopped true when it started a stopped session again (no worker
    # before: from_version nil).
    Restarted = Struct.new(:session_id, :from_version, :version, :was_stopped, keyword_init: true)

    RESTART_WAIT = 10.0
    # A TERMed worker writes its recap on leave (an LLM call) while it still
    # holds the lock: STOP_WAIT plus the recap's own wait (SessionContinue::RECAP_WAIT).
    FALLBACK_STOP_WAIT = 40

    # How long a stop waits for its turn cancel: the Bridge's reply (its
    # read timeout) and then the worker's save, each.
    STOP_CANCEL_WAIT = 3.0
    # How long a stop from the CLI (chi sessions stop, delete, a continue's
    # orphan) waits for the worker to let go of the session, here or
    # through chi web (POST …/stop's wait, capped at it).
    STOP_WAIT = 10
    # How long a stop waits for its session's transition lock (a short
    # hold: a send's shared one, a holder that names nothing) before it is
    # refused (SessionTransition::Busy). A continue naming its new link, a
    # delete or an archive is refused at once (refuse_transitions). An
    # owner-side stop (a worker stopping its delegates) tries once (0): it
    # holds its own owner.lock.
    STOP_LOCK_WAIT = 10
    # The cancel reason of a turn a session stop cancels (Bridge::CANCEL_REASONS):
    # not the user's Stop, which only ends the turn ("user").
    STOP_CANCEL_REASON = "session_stopped"

    # Lifecycle: stop a session's worker (TERM, then CONT) and restart it on
    # the newest chi (its Bridge's POST /exit, else the fallback). Calls
    # SpawnPart's resume_session and the facade's ownership checks. Meant to
    # be loaded through samagotchi/session_manager.
    module LifecyclePart
      # Hand a session to a new worker on the newest chi installed: ask its
      # worker (POST /exit restart: true), which leaves only when nothing would
      # be lost and starts its successor. If the worker cannot be asked, stop
      # it without a stop marker and resume only when disk shows no work to lose.
      # A stopped session (stop marked) is refused :stop_marked, unless
      # +start_stopped+ (a person's restart: the CLI with no agent, the web's
      # Restart): then it is started again as `chi --resume` does (the stop
      # cleared, a worker spawned; a stopping one once its worker has left,
      # else :still_stopping). Its delegates the stop stopped stay stopped.
      # @param start_stopped [Boolean] start a stopped session again
      # @return [Restarted]
      # @raise [OwnedByTUI] a one-turn chi run owns the session
      # @raise [RestartRefused]
      # @raise [ArgumentError] no such session
      def restart_session(session_id, state_dir: nil, wait: RESTART_WAIT, client_id: ClientId::CLI_RESTART, start_stopped: false)
        sd = state_dir || Session.default_state_dir
        session = Session.load(session_id, state_dir: sd) # ArgumentError for none
        # The lifecycle precheck is ALLOWED[:restart] for the state read now
        # (a stop marked refuses, or with start_stopped starts it again, before
        # any worker is asked); the op-local checks (SIGSTOP, start_stopped,
        # features, the Bridge's reply, the fallback) are here.
        reading = SessionLifecycle.read(session_id, state_dir: sd, owner: session_owner(session_id, state_dir: sd))
        cell = SessionLifecycle.allowed(:restart, reading.state)
        raise OwnedByTUI, session_id if cell == :owned_by_tui
        raise Session::NotFound, session_id if cell == :gone

        owner = reading.presence.owner
        # A stopped worker answers neither the ask (READ_TIMEOUT) nor the
        # fallback's TERM (FALLBACK_STOP_WAIT): say so now, not after ~70 s.
        raise RestartRefused.new(session_id, :stopped, pid: owner.pid) if owner&.worker? && ProcessGroup.stopped?(owner.pid)
        # A scratch session's worker comes only from its terminal (ScratchSession).
        if cell == :stop_marked && start_stopped && !session.scratch
          return start_stopped_again(session_id, stopping: reading.state == :stopping, state_dir: sd, wait: wait)
        end
        raise RestartRefused.new(session_id, cell) if SessionLifecycle.verdict(:restart, cell) == :refused

        link = reading.presence.link
        if cell == :fallback
          skew = link.is_a?(WorkerLink::Skew)
          return restart_fallback(session_id, owner: owner, sidecar: (link.sidecar if skew), state_dir: sd, wait: wait,
                                              why: skew ? :skew : :starting_stuck)
        end

        sidecar = link.sidecar
        unless sidecar.features.include?("restart")
          raise RestartRefused.new(session_id, :unsupported, version: sidecar.version)
        end

        begin
          reply = BridgeClient.for_sidecar(session_id, sidecar).request_exit(client_id: client_id, restart: true)
        rescue SystemCallError, IOError => e
          return restart_fallback(session_id, owner: owner, sidecar: sidecar, state_dir: sd, wait: wait, why: :unreachable,
                                                                          error: e)
        end
        raise RestartRefused.new(session_id, reply.json&.fetch("reason", nil) || :failed) if reply.status == 409
        if reply.secret_refused?
          return restart_fallback(session_id, owner: owner, sidecar: sidecar, state_dir: sd, wait: wait, why: :bridge_secret)
        end
        raise RestartRefused.new(session_id, :failed) unless reply.status == 200

        Log.info(:worker, "restart", sid: session_id, from: sidecar.version, by: client_id)
        fresh = WorkerLink.await(session_id, session_dir: Session.session_dir(session_id, state_dir: sd), timeout: wait, unlink: false, interval: 0.1,
                                 until: ->(live) { live.epoch != sidecar.epoch || live.started_at != sidecar.started_at })
        # Timed out: the last outcome, the old worker's Live too, is no successor.
        changed = fresh.live? && (fresh.epoch != sidecar.epoch || fresh.started_at != sidecar.started_at)
        version = fresh.version if changed
        Restarted.new(session_id: session_id, from_version: sidecar.version, version: version)
      end

      # A person's restart of a stopped session: what `chi --resume` does,
      # without a terminal. A stopping one waits (STOP_WAIT) for its worker
      # to leave first; resume_session clears the stop and spawns (or finds
      # the worker another start brought), and any live Bridge within +wait+
      # is the new worker's: there was none.
      # @raise [RestartRefused] :still_stopping
      private def start_stopped_again(session_id, stopping:, state_dir:, wait:)
        if stopping && !wait_for_owner_release(session_id, timeout: STOP_WAIT, state_dir: state_dir)
          raise RestartRefused.new(session_id, :still_stopping)
        end

        resume_session(session_id, state_dir: state_dir)
        Log.info(:worker, "restart_stopped", sid: session_id, stopping: stopping)
        fresh = WorkerLink.await(session_id, session_dir: Session.session_dir(session_id, state_dir: state_dir),
                                             timeout: wait, unlink: false, interval: 0.1)
        Restarted.new(session_id: session_id, from_version: nil, version: (fresh.version if fresh.live?), was_stopped: true)
      end

      private def restart_fallback(session_id, owner:, sidecar:, state_dir:, wait:, why:, error: nil)
        Log.info(:worker, "restart_fallback", sid: session_id, why: why, error: error&.class&.name, msg: error&.message)
        dir = Session.session_dir(session_id, state_dir: state_dir)
        session = Session.load(session_id, state_dir: state_dir)
        holds = restart_fallback_holds(session, dir, state_dir)
        raise RestartRefused.new(session_id, :fallback_held, holds: holds) unless holds.empty?
        raise RestartRefused.new(session_id, :failed, version: sidecar&.version) unless (owner&.pid || 0).to_i.positive?

        # The ask may have taken READ_TIMEOUT: TERM only the owner read at the
        # start; a successor that took the lock meanwhile is awaited, not killed.
        current = session_owner(session_id, state_dir: state_dir)
        if current.nil?
          resume_session(session_id, state_dir: state_dir)
        elsif current.pid == owner.pid && current.started_at == owner.started_at
          begin
            Process.kill("TERM", owner.pid)
          rescue Errno::ESRCH
            nil
          rescue SystemCallError => e
            Log.warn(:worker, "restart_fallback_failed", sid: session_id, why: why, error: e.class.name, msg: e.message)
            raise RestartRefused.new(session_id, :failed, version: sidecar&.version)
          end
          unless wait_for_owner_release(session_id, timeout: FALLBACK_STOP_WAIT, state_dir: state_dir)
            raise RestartRefused.new(session_id, :failed, version: sidecar&.version)
          end

          resume_session(session_id, state_dir: state_dir)
        end
        previous_epoch = sidecar&.epoch
        previous_started_at = sidecar&.started_at
        fresh = WorkerLink.await(session_id, session_dir: dir, timeout: wait, unlink: false, interval: 0.1,
                                 until: ->(live) { live.epoch != previous_epoch || live.started_at != previous_started_at })
        changed = fresh.live? && (fresh.epoch != previous_epoch || fresh.started_at != previous_started_at)
        Restarted.new(session_id: session_id, from_version: sidecar&.version, version: (fresh.version if changed))
      end

      # A task that may still run holds it (RunningTasks.of: a live one, one
      # chi can't verify, an unreadable record); a record left marked
      # running by a crashed worker whose pid is gone doesn't.
      private def restart_fallback_holds(session, session_dir, state_dir)
        holds = []
        holds << :turn_running if session.status == Session::STATUS_RUNNING
        holds << :question_pending if session.pending_question
        holds << :input_queued unless SessionInbox.find_new_input_files(session_dir).empty?
        holds << :background_tasks unless RunningTasks.of([session.id], state_dir: state_dir).empty?
        holds
      end

      # Stop a session by sending TERM (then CONT, for a stopped one) to its process.
      # With +wait+ (seconds), also wait for the owner to let go of the session,
      # so a resume right after spawns a fresh worker instead of finding the
      # dying one.
      # The mark, the cancel and the TERM run under the session's transition
      # lock, held exclusively (kind :stop, +lock_wait+ seconds to take it,
      # a continue naming its new link, a delete or an archive refused at
      # once: SessionTransition.exclusive's refuse_transitions; one this
      # thread holds, a continue's or a delete's, passes through), never the
      # owner wait: a send, a continue or a delete doesn't interleave with
      # them, a refused stop leaves the running turn alone, and a ring
      # wake's start (#wake_for_report) comes before the stop or after it,
      # whole. A turn still running is canceled first, as the web's Cancel
      # does, with reason STOP_CANCEL_REASON: its worker saves it. That is
      # the one Bridge wait under the hold, bounded (STOP_CANCEL_WAIT for
      # the reply, then as long for the save). The TERM stops (and saves)
      # what still runs (WorkerSignals), with a short grace after the marker.
      # @param lock_wait [Numeric] 0 from a worker (it holds an owner.lock:
      #   one try, never a wait)
      # @return [Boolean, nil] with +wait+: whether the owner was gone in time
      # @raise [OwnedByTUI] when the interactive TUI owns the session
      # @raise [SessionTransition::Busy] another change held the lock
      #   past +lock_wait+, or a transition held it (its words name the
      #   holder; a stop's: Busy#taker :stop); nothing was canceled or marked
      def stop_session(session_id, state_dir: nil, wait: nil, lock_wait: STOP_LOCK_WAIT)
        sd = state_dir || Session.default_state_dir
        refuse_tui!(session_id, state_dir: sd)

        under_stop_lock(session_id, sd, lock_wait) do
          refuse_tui!(session_id, state_dir: sd)
          # Mark first: a worker that has not taken the lock yet sees it and
          # exits, and one whose turn is canceled below leaves the messages
          # queued behind it for the next worker instead of starting one.
          Session.mark_stopped(session_id, state_dir: sd)
          cancel_running_turn(session_id, state_dir: sd)
          # The owner read again under the lock: a worker a ring wake started
          # while the stop waited for it is the one to TERM (none: it saw the
          # mark and left).
          owner = session_owner(session_id, state_dir: sd)
          # A stop drops the reminders: a restart's hand-off no successor took
          # yet must not bring them back on the next resume.
          ReminderCarry.remove(Session.session_dir(session_id, state_dir: sd))
          # A deleter or a storage migration holding the lock (chi web, the
          # CLI) is no worker to stop.
          pid = owner&.deleting? || owner&.migrating? ? 0 : owner&.pid.to_i
          begin
            Process.kill("TERM", pid) if pid && pid > 0
          rescue Errno::ESRCH
            nil # already exited
          end
          continue_stopped(pid)
        end
        wait_for_owner_release(session_id, timeout: wait, state_dir: sd) if wait
      end

      # The block under +session_id+'s transition lock, kind :stop, for a
      # saved session; a gone one's folder is never made again (the block
      # alone: Session.mark_stopped's NotFound follows), and a lock file
      # left for a session deleted meanwhile is taken back.
      # @raise [SessionTransition::Busy]
      private def under_stop_lock(session_id, state_dir, lock_wait, &)
        return yield unless Session.exist?(session_id, state_dir: state_dir)

        begin
          SessionTransition.exclusive([session_id], kind: :stop, state_dir: state_dir, deadline: lock_wait,
                                                    refuse_transitions: true, &)
        ensure
          SessionTransition.forget(session_id, state_dir: state_dir)
        end
      end

      # A stopped worker (SIGSTOP, Ctrl-Z) runs its TERM handler only once
      # continued: CONT it after the TERM (as ProcessGroup.stop does), so it
      # leaves now rather than outliving the stop's wait. Best effort: one the
      # TERM ended may be gone already.
      private def continue_stopped(pid)
        Process.kill("CONT", pid) if pid && pid > 0
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      # Cancel the session's running turn over its Bridge and wait (up to
      # STOP_CANCEL_WAIT) for the worker to save it. Best effort: without a
      # live Bridge, or when it doesn't answer within STOP_CANCEL_WAIT (its
      # read timeout: the stop holds the transition lock), the stop goes on
      # as before.
      private def cancel_running_turn(session_id, state_dir:)
        # The file's own status: the stop's mark hides it (Session.load).
        running = -> { Session.load(session_id, state_dir: state_dir).loaded_status == Session::STATUS_RUNNING }
        return unless running.call

        client = WorkerLink.client(session_id, session_dir: Session.session_dir(session_id, state_dir: state_dir),
                                               read_timeout: STOP_CANCEL_WAIT)
        return unless client && client.cancel(reason: STOP_CANCEL_REASON).status == 202

        BridgeClient.poll(STOP_CANCEL_WAIT) { !running.call }
      rescue StandardError => e
        Log.info(:worker, "stop_cancel_failed", sid: session_id, error: e.class.name, msg: e.message)
        nil
      end

      # @return [Boolean] whether the session had no owner within +timeout+ seconds
      def wait_for_owner_release(session_id, timeout:, state_dir:)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
        while session_owner(session_id, state_dir: state_dir)
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep(OwnerLock::RETRY_INTERVAL)
        end
        true
      end
    end

    extend LifecyclePart
  end
end
