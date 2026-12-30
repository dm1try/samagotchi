# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require_relative "session_paths"

module Samagotchi
  # The single-owner lock of a session: whichever process runs the session's
  # Engine (a SessionManager worker or the in-process TUI) holds an exclusive
  # flock on `<session_dir>/owner.lock` for its lifetime. A second would-be
  # owner backs off, so one session never gets two Engines.
  #
  # flock locks belong to the open file description: the kernel releases them
  # when the owner exits (however it dies), Ruby opens files close-on-exec so a
  # spawned grandchild never inherits one, and probing from another descriptor
  # (even in the owner's own process) never releases the owner's lock.
  class OwnerLock
    FILE = "owner.lock"
    # Who holds a "tui" lock now: a -p --non-interactive one-shot
    # (TerminalUI), or an older chi's interactive REPL while an update is
    # under way (N-1). In every refusal's words (SessionManager::OwnedByTUI
    # and the callers that add what they refused); no parentheses: the
    # web's continueRefusal reads "<short> (why)" out of a refusal.
    TUI_BUSY = "in use by a one-turn chi --non-interactive run or an older chi's terminal"
    DEFAULT_WAIT = 2.0
    # The kind a deleter holds the lock as while a session's files go.
    DELETING = "deleting"
    # The kind `chi sessions migrate` holds the lock as while it converts a
    # session's file (StorageMigration): no worker, nothing to signal, and
    # gone in milliseconds. What meets it waits for it (MIGRATING_WAIT:
    # WorkerPresence.settled, a worker taking the lock): the session is
    # never read as being deleted.
    MIGRATING = "migrating"
    # Seconds a delivery, a respawn or a starting worker waits for a
    # migrating holder to let go.
    MIGRATING_WAIT = 5.0
    # The words every reader's refusal carries when a migration still holds
    # the lock past .settled's wait — never a worker's ("a worker is
    # running"): the migration's own, as SessionTransition::Busy words a
    # :migrate hold ("being migrated; try again in a moment").
    MIGRATING_BUSY = "being migrated; try again in a moment"
    RETRY_INTERVAL = 0.05
    # Let a delete retry past an owner's momentary shared-lock probe.
    PROBE_WAIT = 2 * RETRY_INTERVAL
    OWNER_READ_ATTEMPTS = 10
    # Seconds .await_release waits past a leaving worker's own budget: its
    # last save, the task watch's absorb, its exit.
    LEAVE_MARGIN = 5.0
    # Seconds between .await_release's looks at the lock.
    RELEASE_POLL = 0.1

    # Who holds the lock, as .owner reads it from the lock file. Its fields
    # may be nil for a moment right after acquisition.
    # kind: "worker", "tui", "deleting" (Owner#deleting?), "migrating"
    # (Owner#migrating?) or "update" (a chi update: UpdateLock, whose folder
    # is no session's); pid as written (an Integer). leaving_at (an
    # ISO 8601 time) and leave_wait (seconds): set once a worker is leaving
    # (#mark_leaving), its Bridge closed, the lock held for its last work
    # (the recap on leave) for up to leave_wait.
    Owner = Data.define(:pid, :kind, :started_at, :leaving_at, :leave_wait) do
      def initialize(pid: nil, kind: nil, started_at: nil, leaving_at: nil, leave_wait: nil) = super

      # The interactive TUI's: it reads no input files and takes no notes.
      def tui? = kind == "tui"

      def worker? = kind == "worker"

      # A deleter removing the session's files (SessionManager's
      # remove_session_files): no worker, nothing to signal.
      def deleting? = kind == DELETING

      # A storage migration converting the session's file (StorageMigration):
      # no worker, nothing to signal, gone in a moment.
      def migrating? = kind == MIGRATING

      # A worker that closed its Bridge and releases the lock once its
      # last work is done.
      def leaving? = worker? && !leaving_at.nil?

      # Seconds of its leave_wait still to run at +now+ (0 when past).
      def leave_left(now = Time.now)
        started = Time.iso8601(leaving_at.to_s)
        [leave_wait.to_f - (now - started), 0.0].max
      rescue ArgumentError
        leave_wait.to_f
      end
    end

    # Take the lock, retrying for up to +wait+ seconds (another process's
    # #owner probe holds it for a moment). On success the owner's pid and kind
    # are written into the lock file for #owner to report.
    # @param session_dir [String]
    # @param kind [String] "worker", "tui", DELETING, MIGRATING or UpdateLock::KIND
    # @return [OwnerLock, nil] nil when another owner holds it
    def self.acquire(session_dir, kind:, wait: DEFAULT_WAIT)
      FileUtils.mkdir_p(session_dir)
      # Held open on purpose: the flock lives as long as the OwnerLock (#release closes it).
      file = File.open(path(session_dir), File::RDWR | File::CREAT, 0o644) # rubocop:disable Style/FileOpen
      deadline = monotonic_now + wait.to_f
      until file.flock(File::LOCK_EX | File::LOCK_NB)
        if monotonic_now >= deadline
          file.close
          return nil
        end
        sleep(RETRY_INTERVAL)
      end
      new(file, kind: kind)
    end

    # Session +session_id+'s live owner: the lock holder (.owner) of its
    # dir in +state_dir+. The pid file workers once wrote is never read: a
    # stale one whose pid the OS reused would make a session look owned.
    # +state_dir+ is required: a caller resolves its own default
    # (Session.default_state_dir), so a spec that points it elsewhere
    # points this read there too.
    # @return [Owner, nil]
    def self.for_session(session_id, state_dir:)
      owner(SessionPaths.session_dir(session_id, state_dir: state_dir))
    end

    # The holder of +session_dir+ once a storage migration's hold is waited
    # out: a migration (`chi sessions migrate`, StorageMigration) holds the
    # lock as MIGRATING for the milliseconds it converts the session's file
    # — no worker, nothing to signal. Readers that decide on the session
    # (a delete, an archive, a schedule's busy check, a deleter taking the
    # lock as DELETING) wait for it up to +wait+ (MIGRATING_WAIT, looked
    # at every RETRY_INTERVAL, as WorkerBoot#owner_lock_for does) and then
    # read the session as it is after the conversion; a holder still
    # migrating past the wait is returned as it is, and every reader
    # refuses it as a migration (MIGRATING_BUSY), never as a worker's.
    # A holder that is not migrating is returned at once.
    # @param session_dir [String]
    # @return [Owner, nil] the holder after the wait (still migrating past
    #   it, or gone)
    def self.settled(session_dir, wait: MIGRATING_WAIT)
      deadline = monotonic_now + wait.to_f
      loop do
        holder = owner(session_dir)
        return holder unless holder&.migrating?
        return holder if monotonic_now >= deadline

        sleep(RETRY_INTERVAL)
      end
    end

    # The current owner, read without disturbing it.
    # @param session_dir [String]
    # @return [Owner, nil] while held, nil when free
    def self.owner(session_dir)
      File.open(path(session_dir), File::RDONLY) do |file|
        # An empty record: a new owner that hasn't written its own yet, or one
        # that lets go (#release). Retry briefly, the lock first each time,
        # rather than report an owner of unknown kind, or one of a free lock.
        data = {}
        OWNER_READ_ATTEMPTS.times do
          if file.flock(File::LOCK_SH | File::LOCK_NB)
            file.flock(File::LOCK_UN)
            return nil
          end
          data = parse(File.read(file.path))
          break unless data.empty?

          sleep(RETRY_INTERVAL / 5)
        end
        Owner.new(pid: data["pid"], kind: data["kind"], started_at: data["started_at"],
                  leaving_at: data["leaving_at"], leave_wait: data["leave_wait"])
      end
    rescue Errno::ENOENT
      nil
    end

    # Wait for a leaving worker (Owner#leaving?) to release the lock: up to
    # its leave_wait still to run plus LEAVE_MARGIN, looking every
    # RELEASE_POLL seconds. A later mark seen meanwhile (#mark_leaving: the
    # teardown's, after a leave's shorter one) moves the end out, never in.
    # Released once nobody holds it or someone else does (a new owner).
    # An owner that isn't leaving (a live worker, a
    # stuck one, a one-turn chi run) or no owner returns at once. A Ctrl-C (Interrupt)
    # stops the wait as it would any sleep.
    # @param on_wait [#call, nil] called once with the Owner before waiting
    # @return [Symbol] :not_leaving, :released, or :timeout (still held)
    def self.await_release(session_dir, on_wait: nil, margin: LEAVE_MARGIN, clock: method(:monotonic_now),
                           sleeper: method(:sleep), now: -> { Time.now })
      holder = owner(session_dir)
      return :not_leaving unless holder&.leaving?

      on_wait&.call(holder)
      deadline = clock.call + holder.leave_left(now.call) + margin
      loop do
        current = owner(session_dir)
        # Let go: no owner, or another one (a restart's successor that took
        # the lock between two looks; a leaving owner never stops leaving).
        return :released unless current&.leaving? && [current.pid, current.started_at] == [holder.pid, holder.started_at]

        if [current.leaving_at, current.leave_wait] != [holder.leaving_at, holder.leave_wait]
          holder = current
          deadline = [deadline, clock.call + holder.leave_left(now.call) + margin].max
        end
        return :timeout if clock.call >= deadline

        sleeper.call(RELEASE_POLL)
      end
    end

    def self.path(session_dir)
      File.join(session_dir, FILE)
    end

    def self.parse(raw)
      data = JSON.parse(raw.to_s)
      data.is_a?(Hash) ? data : {}
    rescue JSON::ParserError
      {}
    end
    private_class_method :parse

    def self.monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
    private_class_method :monotonic_now

    attr_reader :kind

    def initialize(file, kind:)
      @file = file
      @kind = kind.to_s
      @record = { "pid" => Process.pid, "kind" => @kind, "started_at" => Time.now.iso8601(3) }
      write_record
    end

    # The holder is leaving: its Bridge is closed and it releases the lock
    # within +wait+ seconds (its recap on leave's timeout), which
    # .await_release reads. .owner retries the moment the file is empty.
    # Marked again (a worker's teardown after its leave), the later end
    # wins: a mark that ends sooner than the one written changes nothing.
    # @param wait [Numeric]
    def mark_leaving(wait:, now: Time.now)
      return if @file.closed?

      if @record["leaving_at"]
        written = Owner.new(leaving_at: @record["leaving_at"], leave_wait: @record["leave_wait"])
        return if written.leave_left(now) >= wait.to_f
      end
      @record = @record.merge("leaving_at" => now.iso8601(3), "leave_wait" => wait.to_f)
      write_record
    end

    def write_record
      @file.truncate(0)
      @file.rewind
      @file.write(JSON.generate(@record))
      @file.flush
    end
    private :write_record

    # Release the lock (process exit releases it too). Emptied first: the
    # next owner has the lock a moment before it writes its record, and until
    # then a reader (.owner) would take this one's, leaving_at and all, for its.
    def release
      return if @file.closed?

      begin
        @file.truncate(0)
      rescue SystemCallError
        nil # the lock goes all the same
      end
      @file.flock(File::LOCK_UN)
      @file.close
    end
  end
end
