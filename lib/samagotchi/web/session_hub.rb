# frozen_string_literal: true

require "json"
require "monitor"
require "time"

require_relative "../session"
require_relative "../session_manager"
require_relative "../session_continue"
require_relative "../schedules"
require_relative "../background_thread"
require_relative "../bridge_client"
require_relative "../worker_link"
require_relative "../worker_presence"
require_relative "../config"
require_relative "../log"
require_relative "../installed_versions"
require_relative "../pages"
require_relative "../version"
require_relative "session_summary"
require_relative "left_tasks"

module Samagotchi
  module Web
    # chi web's one in-memory projection of the session list, fed by a cheap
    # watcher over the state dir, pushed to every open tab (GET /api/events).
    # Files stay the source of truth; workers and the Bridge don't know it.
    #
    # Every session-JSON writer goes tmp + rename, and rename-into-dir and
    # unlink bump the parent dir's mtime, so one stat of the state dir says
    # "some session file changed" and one stat of `<id>/` says "recap.json
    # or bridge.json appeared, changed or went". Nothing in-place is
    # watched: owner.lock is read by the owner probes.
    #
    # #scan does one pass and is driven by the tick thread (#start) or by a
    # spec. Scan, #touch, the projection and the deliveries all run under
    # one Monitor, and a subscriber is added and its snapshot taken as one
    # step under it, so no stale upsert can follow a fresh snapshot.
    class SessionHub
      SCAN_INTERVAL = 1.0
      # What an info route says about updates when there is no hub at all:
      # this chi's version, and nothing known of the rest. The one place this
      # is written (Web::App#handle_info and the remote info route).
      HUBLESS_STATE = { version: Samagotchi::VERSION, installed: nil, available: nil, update_blocked: nil,
                        auto: "off", restart: "idle", auto_offers: nil }.freeze

      # The flock leaves no file trace when its holder dies, so owners are
      # probed: every tick for the sessions the projection believes owned
      # (a handful; OwnerLock.owner is open + LOCK_SH|LOCK_NB + close), and
      # all sessions this often (a one-shot or an older chi's REPL that
      # opened an old session without saving it has no file signal until its first save).
      # A crashed continue is looked for (every session folder searched) this often too.
      FULL_PROBE_INTERVAL = 10.0
      SCHEDULE_TICK_STOP_WAIT = 5.0
      # A stamp before the first look (nil is a folder that isn't there).
      UNSEEN = Object.new.freeze
      SWEEP_STOP_WAIT = 5.0
      # A changing sessions folder (a worker saves several times a turn) reads
      # the schedule marks again at most this often (#schedule_marks_due?).
      MARKS_FOLDER_INTERVAL = 5.0

      # What a subscriber gets: `session` with {session: summary} for an
      # upsert, `session_gone` with {id:} for a removal, `chi` with
      #   the #chi_state fields when chi version state changes, `chi_notice`
      #   (#publish_notice) and `schedule_disabled` (#publish_disabled: any
      #   ticker's budget turn-off) for the Push::Notifier, and `pages` (no data)
      #   when the pages' scripts folder or a page's result changed (#check_pages). seq is
      #   monotonic per hub, for the log's sake: there is no replay.
      Event = Struct.new(:type, :seq, :data, keyword_init: true)

      # The projection's entry: the summary the page sees, the parsed
      # (messages-less) Session it was built from, and the stamps that say
      # whether anything changed: the file's [mtime, size], the session
      # dir's mtime, and the live stamp {pid, kind, bridge_started_at} so
      # a change of worker is a change even when `owner` reads the same.
      # summary_of is the Session the summary was last built from: another
      # than `session` when that build raised (.chain_row).
      Entry = Struct.new(:session, :summary, :stamp, :dir_stamp, :owner, :live, :summary_of, keyword_init: true)

      # One entry's row for the schedule marks' chain walk
      # (Schedules.session_marks(sessions:)): the id inside its file, as a
      # session listing keys it, and the archive flag its summary read; a
      # summary older than the session (its last build raised) has the
      # marker read again. nil for an entry with no summary (never shown,
      # gone for the marks too).
      # @return [SessionChain::Links::Row, nil]
      def self.chain_row(entry, state_dir:)
        session = entry.summary && entry.session
        return nil unless session

        archived = if entry.summary_of.equal?(session) then entry.summary[:archived]
                   else ArchiveStore.archived?(Session.session_dir(session.id, state_dir: state_dir))
                   end
        SessionChain::Links::Row.new(id: session.id, continues: session.continues, archived: archived,
                                     created_at: session.created_at)
      end

      # Returned by #subscribe.
      class Subscription
        def initialize(sink, hub)
          @sink = sink
          @hub = hub
        end

        def call(event)
          @sink.call(event)
        end

        def unsubscribe
          @hub.unsubscribe(self)
        end
      end

      # @param state_dir [String] the sessions dir (Session.default_state_dir)
      # @param manager [#session_owner, #retention_sweep_if_due] SessionManager,
      #   or a stand-in
      # @param now [#call] a monotonic clock in seconds (specs drive it)
      # @param installed_versions [#newest] what is installed (InstalledVersions)
      # @param update_auto [String] update.auto, said in the chi state (the page's wording)
      # @param update_restart [String] update.restart, said beside it (whether
      #   a newer installed chi restarts by itself: no Restart toast)
      # @param pages_dir [String, nil] the pages' scripts folder
      #   (Pages.scripts_dir, which Server.start passes), watched for the
      #   `pages` event; nil watches none
      # @param page_results_dir [String, nil] the folder of the pages' results
      #   (Pages.state_dir, passed beside it), watched for the same event: a
      #   run, whoever made it; nil watches none
      def initialize(state_dir:, manager: SessionManager, now: nil, scan_interval: SCAN_INTERVAL,
                     full_probe_interval: FULL_PROBE_INTERVAL, installed_versions: InstalledVersions.new,
                     update_auto: Config.get("update.auto"), update_restart: Config.get("update.restart"),
                     pages_dir: nil, page_results_dir: nil)
        @state_dir = state_dir
        @pages_dir = pages_dir
        @page_results_dir = page_results_dir
        @pages_stamp = UNSEEN
        @update_auto = update_auto
        @update_restart = update_restart
        @installed_versions = installed_versions
        @installed = nil
        @available = nil
        @update_blocked = nil
        @auto_offers = nil
        @update_state = nil
        @manager = manager
        @now = now || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @scan_interval = scan_interval
        @full_probe_interval = full_probe_interval
        @monitor = Monitor.new
        @sessions = {}      # id → Entry
        @subscribers = []
        @seq = 0
        @dir_mtime = nil    # the state dir's mtime at the last glob
        @root_cache = {}    # folder → project root, for sessions saved before project_root
        @next_full_probe = nil
        @next_schedule_tick = nil
        @next_notice_claim = nil
        @schedule_tick_in_flight = false
        @schedule_tick_thread = nil
        # Schedules.session_marks, cached (#schedule_marks_due?,
        # #recompute_schedule_marks): session id → its marks. Read again when
        # schedules.json's stamp changed or the disabled-notice claim came due
        # (#claim_disabled_if_due: stale), and when the sessions folder did
        # (#scan_files) or a session's archived or continues flag (#refresh)
        # at most once every MARKS_FOLDER_INTERVAL.
        @schedule_marks = {}
        # The tasks that sessions with no worker left running (#look_at_left_tasks).
        @left_tasks = LeftTasks.new
        @schedules_stamp = UNSEEN
        @schedule_marks_stale = true
        @schedule_marks_folder_changed = false
        @schedule_marks_read_at = nil
        # The marks reads in the order they were decided (#schedule_marks_due?
        # hands out the next), and the newest swapped in: two scans at once
        # (the tick thread's, AutoUpdate#finish's) never swap an older read
        # in after a newer one.
        @schedule_marks_reads = 0
        @schedule_marks_swapped = 0
        @sweep_thread = nil
        @wakeup = Queue.new # stop wakes the tick thread out of its sleep
        @thread = nil
        @stopped = false
        @scanned = false
      end

      # Spawn the tick thread (idempotent). Logs nothing: Server.start's
      # start and stop lines are the web log's.
      def start
        return self if @thread&.alive?

        @stopped = false
        @thread = BackgroundThread.start("session-hub", area: :web, kind: :loop) { run_loop }
        self
      end

      # End the tick thread (idempotent); the event loops see #stopped?.
      def stop
        @stopped = true
        @wakeup << :stop
        thread = @thread
        @thread = nil
        thread&.join(@scan_interval + 1.0)
        drain_schedule_tick(timeout: SCHEDULE_TICK_STOP_WAIT)
        sweep_thread = @monitor.synchronize { @sweep_thread }
        sweep_thread&.join(SWEEP_STOP_WAIT)
        nil
      end

      def stopped?
        @stopped
      end

      # One pass: what changed on disk since the last one, emitted. Every
      # +full_probe_interval+ it also probes every session's owner and
      # looks at the tasks that sessions with no worker left running, and
      # gives the retention sweep its chance (it used to run on
      # GET /api/sessions, which the page no longer calls). Before it reads
      # the files, such a pass (the first one too) also brings back a session
      # that a crashed continue left archived: the page reads this projection,
      # not the listings that repair for themselves, so it shows the session
      # again within that interval.
      def scan(tick: true)
        full, marks_read, rows, left = @monitor.synchronize do
          full = full_probe_due?
          SessionContinue.repair_interrupted(state_dir: @state_dir) if full
          scan_files
          check_pages
          @sessions.each_key { |id| refresh(id, probe: full) }
          @scanned = true
          if full
            check_installed
          end
          marks_read = schedule_marks_due? ? (@schedule_marks_reads += 1) : nil
          # The chain rows as of this scan's refreshes, taken with the decision.
          [full, marks_read, marks_read && chain_rows, @left_tasks.due(all: full)]
        end
        # Outside the projection's lock: a ps per task.
        look_at_left_tasks(left)
        # Outside the projection's lock: schedules.json and the chain walks.
        recompute_schedule_marks(marks_read, rows) if marks_read
        sweep_if_due if full
        # Outside the projection's lock: a firing can wait for a recap.
        schedule_tick if tick
        nil
      end

      # Whether the files were read once: before that a session missing here
      # may only be one not read yet (#touch adds single ones).
      def scanned? = @monitor.synchronize { @scanned }

      # Launch at most one sweep; neither projection readers nor requests
      # wait for its per-session task stops.
      def sweep_if_due
        @monitor.synchronize do
          return if @stopped || @sweep_thread&.alive?

          @sweep_thread = BackgroundThread.start("session-sweep", area: :web, kind: :one_shot) { sweep }
        end
        nil
      end

      # The newest installed chi as of the last full probe (nil: unknown).
      def installed
        @monitor.synchronize { @installed }
      end

      # Look at what is installed now, not at the next full probe (after an
      # install): a change is the usual `chi` event.
      # @return [String, nil] the newest installed chi
      def refresh_installed
        @monitor.synchronize do
          check_installed
          @installed
        end
      end

      # An accepted answer ends the wait before the worker has saved its
      # resumed session. Clear that question from the projection now.
      def resolve_question(id, question_id:)
        return nil unless Session.valid_id?(id)

        @monitor.synchronize do
          entry = @sessions[id]
          pending = entry&.summary&.dig(:pending_question)
          next unless pending && pending[:id].to_s == question_id.to_s

          answered = { pending_question: nil }
          answered[:now] = SessionNow.answered(entry.summary[:status]) if entry.summary.dig(:now, :phase) == "waiting"
          entry.summary = entry.summary.merge(answered)
          emit("session", session: entry.summary)
        end
        nil
      end

      # The complete chi version state used by event snapshots and info routes.
      def chi_state
        @monitor.synchronize do
          { version: VERSION, installed: @installed, available: @available, update_blocked: @update_blocked,
            auto: @update_auto, restart: @update_restart, auto_offers: @auto_offers }
        end
      end

      # Publish the update check's answer without holding the Monitor while it
      # fetches releases. A newly selected release may carry a one-shot push hint.
      def update_available(available:, blocked:, notify: false)
        @monitor.synchronize do
          changed = available != @available || blocked != @update_blocked
          @available = available
          @update_blocked = blocked
          emit("chi", chi_state.merge(notify ? { update_notice: true } : {})) if changed || notify
        end
        nil
      end

      # AutoUpdate won't (or hasn't, for long) restart onto +version+ by itself:
      # the page offers the restarts for it, in spite of update.auto. In memory:
      # AutoUpdate says it again after a chi web restart.
      def auto_offer_restart(version)
        @monitor.synchronize do
          next if @auto_offers == version

          @auto_offers = version
          emit("chi", chi_state)
        end
        nil
      end

      # Publish the owner-triggered update's progress or result for current
      # tabs, and retain the latest state for a reconnect's snapshot.
      def publish_update(state:, rows:, progress: nil, operation: nil, version: nil, auto: false)
        @monitor.synchronize do
          @update_state = { state: state, rows: rows }
          @update_state[:auto] = true if auto
          @update_state[:operation] = operation unless operation.nil?
          @update_state[:version] = version unless version.nil?
          @update_state[:progress] = progress unless progress.nil?
          emit("chi_update", @update_state)
        end
        nil
      end

      def update_state
        @monitor.synchronize { @update_state&.dup }
      end

      # What the automatic update (AutoUpdate) has to tell the owner's phone:
      # a `chi_notice` event for the Push::Notifier, not for the page (the
      # `chi_update` frames are the page's), and not kept for a snapshot.
      # @param kind [String] installed, updated or failed
      # @param version [String] the release it is about
      # @param notes [Hash] detail:, kept:, merged: (counts of edited files that
      #   stayed behind and that took the update), restarted:, left:
      def publish_notice(kind:, version:, **notes)
        @monitor.synchronize { emit("chi_notice", { kind: kind, version: version, **notes }) }
        nil
      end

      # Rescan one session now (its file, its folder, its owner), for the
      # page's own actions: no waiting for the next tick.
      def touch(id)
        return nil unless Session.valid_id?(id)

        @monitor.synchronize do
          path = Session.session_file(id, state_dir: @state_dir)
          if File.file?(path)
            @sessions[id] ||= Entry.new
            refresh(id, probe: true)
          elsif @sessions.key?(id)
            drop(id)
          end
        end
        nil
      end

      # The projection as the list route answers it: sorted, and only
      # +project_root+'s sessions when one is given (nil: every session, as
      # outside a repo).
      # @return [Array<Hash>] summaries
      def snapshot(**) = entries(**).map(&:first)

      # The same rows for a reader on this side that needs what a summary
      # leaves out (driver, first_turn_client_id): each summary with the
      # Session it was built from (messages-less; read only).
      # @return [Array<Array(Hash, Session)>] taken in one step
      def entries(project_root: nil, sort: "updated_at", order: "desc")
        @monitor.synchronize do
          entries = @sessions.values.reject { |e| e.summary.nil? }
          entries = entries.select { |e| e.summary[:project_root] == project_root } if project_root
          key = sort.to_s == "created_at" ? :created_at : :updated_at
          sorted = entries.sort_by { |e| Session.sort_time(e.summary[key]) }
          sorted.reverse! unless order.to_s == "asc"
          sorted.map { |e| [e.summary, e.session] }
        end
      end

      # One session's summary as the projection holds it; nil for one the hub
      # hasn't seen.
      # @return [Hash, nil]
      def summary(id)
        @monitor.synchronize { @sessions[id]&.summary }
      end

      # A session's folder as the projection holds it (its file's, read at
      # the last scan or touch): what a live read that loads no session
      # file checks refs against. nil for a session the hub hasn't seen.
      # @return [String, nil]
      def working_directory(id)
        @monitor.synchronize { @sessions[id]&.session&.working_directory }
      end

      # Register a sink (#call(event)). With +snapshot:+ the current
      # projection comes back with the handle, taken in the same step, so
      # every event after it is newer than it.
      # @return [Subscription, (Subscription, Array<Hash>)]
      def subscribe(sink, snapshot: false, project_root: nil)
        @monitor.synchronize do
          handle = Subscription.new(sink, self)
          @subscribers << handle
          return handle unless snapshot

          [handle, self.snapshot(project_root: project_root)]
        end
      end

      def unsubscribe(handle)
        @monitor.synchronize { !@subscribers.delete(handle).nil? }
      end

      # chi web can be the scheduler when the user opts in (schedule.auto_tick):
      # the same tick cron runs, gated by schedule.tick_interval_minutes and
      # sharing schedules.lock, so cron and the hub never both fire. The scan
      # loop only launches one tick at a time; it does not wait for a firing.
      # The disabled notices any ticker left are pushed from here too, with
      # auto_tick off as well (#claim_disabled_if_due). Only the scan(tick:
      # true) path gets here: server.rb's seeding scan(tick: false) runs before
      # the Notifier subscribes, and a notice claimed then would reach no one.
      # @return [Thread, nil] the Thread it started, or nil when it started none.
      def schedule_tick
        claim_disabled_if_due
        return nil unless Config.get("schedule.auto_tick")

        now = @now.call
        @monitor.synchronize do
          if @schedule_tick_in_flight || (@next_schedule_tick && now < @next_schedule_tick)
            nil
          else
            @next_schedule_tick = now + (Samagotchi::Schedules.tick_interval_minutes * 60)
            @schedule_tick_in_flight = true
            @schedule_tick_thread = BackgroundThread.start("schedule-tick", area: :web, kind: :one_shot) { run_schedule_tick }
          end
        end
      rescue StandardError => e
        @monitor.synchronize do
          if @schedule_tick_in_flight && @schedule_tick_thread.nil?
            @schedule_tick_in_flight = false
            @next_schedule_tick = nil
          end
        end
        Log.warn(:web, "schedule_tick_failed", error: e.class.name, msg: e.message)
        nil
      end

      # The tick's body on the caller's thread (the specs call it directly;
      # #schedule_tick runs it on its own thread).
      def run_schedule_tick
        schedules = Samagotchi::Schedules.new(state_dir: @state_dir)
        # Stopping kills a condition's CMD (its process group) and runs no more.
        schedules.tick(now: Time.now, cancelled: -> { stopped? })
        # Right after the tick, so a turn-off of this tick is pushed now.
        retry_notices_next_scan if publish_disabled(schedules)
      rescue StandardError => e
        Log.warn(:web, "schedule_tick_failed", error: e.class.name, msg: e.message)
      ensure
        @monitor.synchronize do
          @schedule_tick_in_flight = false
          @schedule_tick_thread = nil
        end
      end

      # Whether a schedule tick is at work (started, not finished).
      def schedule_tick_running?
        @monitor.synchronize { @schedule_tick_in_flight }
      end

      # Waits for a running schedule tick to finish (it does not start one).
      # @return [Boolean] true once no tick is running, else false.
      def drain_schedule_tick(timeout:)
        thread = @monitor.synchronize { @schedule_tick_thread }
        thread&.join(timeout)
        @monitor.synchronize { !@schedule_tick_in_flight }
      end

      private

      def run_loop
        until @stopped
          begin
            scan
          rescue StandardError => e
            Log.warn(:web, "hub_scan_failed", error: e.class.name, msg: e.message)
          end
          @wakeup.pop(timeout: @scan_interval)
        end
      end

      def full_probe_due?
        now = @now.call
        return false if @next_full_probe && now < @next_full_probe

        @next_full_probe = now + @full_probe_interval
        true
      end

      def sweep
        @manager.retention_sweep_if_due(state_dir: @state_dir)
      rescue StandardError => e
        Log.warn(:web, "retention_sweep_failed", error: e.class.name, msg: e.message)
      end

      # Once per schedule.tick_interval_minutes: a lock-free read of
      # schedules.json (Schedules#claim_disabled_notices), so a cron tick's or
      # a run-now's turn-off reaches the phone within one interval. A claim
      # that found notices but the lock held (a tick at work) is tried again
      # at the next scan, not a whole interval later.
      def claim_disabled_if_due
        now = @now.call
        due = @monitor.synchronize do
          next false if @next_notice_claim && now < @next_notice_claim

          @next_notice_claim = now + (Samagotchi::Schedules.tick_interval_minutes * 60)
          # The marks are read again at the next scan too: a target that
          # changed with neither schedules.json nor the sessions folder.
          @schedule_marks_stale = true
          true
        end
        retry_notices_next_scan if due && publish_disabled(Samagotchi::Schedules.new(state_dir: @state_dir))
      end

      def retry_notices_next_scan
        @monitor.synchronize { @next_notice_claim = nil }
      end

      # A recurring schedule a ticker turned off by its budget (any ticker: the
      # notice is in schedules.json, Schedules#claim_disabled_notices): one
      # `schedule_disabled` event each, for the Push::Notifier (the page has no
      # listener), emitted the way #publish_notice does, after the claim let
      # the lock go. +at+ is the disabling tick's time; +session_id+ is the
      # session the schedule acts on. The claim clears each notice before it
      # is emitted: the Notifier's dedupe is per process, so two chi webs on
      # one state dir would otherwise both push it.
      # @return [Boolean] true: there were notices but the lock was held
      def publish_disabled(schedules)
        held = false
        schedules.claim_disabled_notices(now: Time.now, on_lock_held: -> { held = true }).each do |data|
          @monitor.synchronize { emit("schedule_disabled", data) }
        rescue StandardError => e
          Log.warn(:web, "schedule_disabled_failed", id: data[:id], error: e.class.name, msg: e.message)
        end
        held
      rescue StandardError => e
        Log.warn(:web, "schedule_notices_failed", error: e.class.name, msg: e.message)
        false
      end

      # A change (the first look too, unless it finds nothing) is a `chi`
      # event: chi web's terminal line and the open tabs hear it.
      def check_installed
        newest = @installed_versions.newest
        return if newest == @installed

        @installed = newest
        emit("chi", chi_state)
        refresh_worker_compat
      rescue StandardError => e
        Log.warn(:web, "installed_check_failed", error: e.class.name, msg: e.message)
      end

      def refresh_worker_compat
        # An installed-version change can stale a worker without changing its files.
        @sessions.each_value do |entry|
          summary = entry.summary
          next unless summary&.dig(:worker_version)

          compatibility = Compat.verdict(worker_version: summary[:worker_version], version: @installed || VERSION).to_s
          next if summary[:worker_compat] == compatibility

          entry.summary = summary.merge(worker_compat: compatibility)
          emit("session", session: entry.summary)
        end
      end

      # Whether the schedule marks are to be read again (under the lock; the
      # read itself is #recompute_schedule_marks', outside it): schedules.json's
      # stamp changed or the cache is stale, read now; the sessions folder
      # (or a session's chain flags) changed, read once MARKS_FOLDER_INTERVAL has passed since the last
      # read (the change stays noted until then). A scan where nothing
      # changed costs one stat.
      def schedule_marks_due?
        stamp = schedules_stamp
        now = @now.call
        folder_due = @schedule_marks_folder_changed &&
                     (@schedule_marks_read_at.nil? || now - @schedule_marks_read_at >= MARKS_FOLDER_INTERVAL)
        return false unless @schedule_marks_stale || stamp != @schedules_stamp || folder_due

        @schedules_stamp = stamp
        @schedule_marks_stale = false
        @schedule_marks_folder_changed = false
        @schedule_marks_read_at = now
        true
      end

      # The schedules waiting on each session (Schedules.session_marks: one
      # read of schedules.json, the chains walked over +rows+, the
      # projection's, #chain_rows: no session listing), read outside the
      # lock; the lock is taken only to swap the cache in and re-emit the
      # sessions whose marks changed. +read+ is the read's number (#scan):
      # one older than the newest swapped in is dropped (what changed since
      # its decision is noted for a later read).
      def recompute_schedule_marks(read, rows)
        marks = Samagotchi::Schedules.session_marks(state_dir: @state_dir, sessions: rows)
        @monitor.synchronize do
          next if read <= @schedule_marks_swapped

          @schedule_marks_swapped = read
          next if marks == @schedule_marks

          @schedule_marks = marks
          refresh_schedule_marks
        end
      end

      # What became of the tasks in +watches+ (LeftTasks#due: a new one's
      # first look, every one's at a full probe), a `session` event where
      # the number changed.
      def look_at_left_tasks(watches)
        watches.each do |id, watch|
          answer = watch.look
          @monitor.synchronize do
            next unless @left_tasks.answered(id, watch, answer)

            entry = @sessions[id]
            next if entry&.summary.nil? || entry.summary[:running_tasks] == answer.count

            entry.summary = entry.summary.merge(running_tasks: answer.count)
            emit("session", session: entry.summary)
          end
        end
      end

      # Every shown session's chain row (.chain_row), under the lock: frozen
      # values, nothing shared with a later refresh.
      def chain_rows
        @sessions.each_value.filter_map { |entry| self.class.chain_row(entry, state_dir: @state_dir) }
      end

      def schedules_stamp
        stat = File.stat(File.join(File.dirname(File.expand_path(@state_dir)), Samagotchi::Schedules::FILE))
        [stat.mtime, stat.size]
      rescue SystemCallError
        nil
      end

      # A change of the cached marks alone changes no session's stamps, so
      # #refresh didn't rebuild those summaries: each whose shown marks
      # differ gets them merged in and its `session` event again (as
      # #refresh_worker_compat), built the way SessionSummary.build builds them
      # (its stop read again for a session with marks: one presence read).
      def refresh_schedule_marks
        @sessions.each do |id, entry|
          summary = entry.summary
          next if summary.nil?

          cached = @schedule_marks[id]
          stopped = !Array(cached).empty? && Samagotchi::Schedules::BusyPart.stop_holds?(WorkerPresence.read(id, state_dir: @state_dir))
          marks = SessionSummary.schedule_marks_shown(cached, stopped)
          next if summary[:schedule_marks] == marks

          entry.summary = summary.merge(schedule_marks: marks)
          emit("session", session: entry.summary)
        end
      end

      # The pages: their scripts folder (creating, renaming in or removing a
      # script changes its mtime) and each page's result (#page_results), one
      # folder read and a stat a page every tick, no file opened. A change in
      # either is one `pages` event, on which the page reads GET /api/pages
      # again. The first look only stores the stamps; a folder that appears
      # or goes is a change.
      def check_pages
        stamp = [@pages_dir && dir_mtime(@pages_dir), @page_results_dir && page_results]
        changed = !@pages_stamp.equal?(UNSEEN) && stamp != @pages_stamp
        @pages_stamp = stamp
        emit("pages", {}) if changed
      end

      # Each page's result file, page name => [inode, mtime, size]. Every end
      # of a run, good or failed, goes through Pages::Store.write, which
      # renames a new file in: the stamp changes even within a second. Not the
      # page folder's own mtime: the write's temporary file moves that before
      # the result is there.
      def page_results
        Dir.children(@page_results_dir).each_with_object({}) do |name, stamps|
          next unless Pages.valid_name?(name) # NAME.lock is beside the folders

          stat = File.stat(File.join(@page_results_dir, name, Pages::Store::OUTPUT))
          stamps[name] = [stat.ino, stat.mtime, stat.size]
        rescue SystemCallError
          next # no result yet, or removed since the folder was read
        end
      rescue SystemCallError
        {} # no page ever ran
      end

      # The state dir's files: a new id is parsed and emitted, an id gone
      # from disk is dropped, a changed file is re-parsed. Skipped when the
      # dir's mtime says nothing was renamed in or unlinked since.
      def scan_files
        dir_stat = begin
          File.stat(@state_dir)
        rescue SystemCallError
          nil
        end
        if dir_stat.nil?
          @sessions.keys.each { |id| drop(id) }
          @dir_mtime = nil
          return
        end
        return if dir_stat.mtime == @dir_mtime

        @dir_mtime = dir_stat.mtime
        # A session saved, made, archived or gone: a schedule's target may be another link now.
        @schedule_marks_folder_changed = true
        on_disk = Dir.glob(File.join(@state_dir, "*#{SessionPaths::FILE_EXT}")).to_h do |path|
          [File.basename(path, SessionPaths::FILE_EXT), path]
        end.select { |id, _| Session.valid_id?(id) }
        (@sessions.keys - on_disk.keys).each { |id| drop(id) }
        on_disk.each_key { |id| @sessions[id] ||= Entry.new }
      end

      # Bring one entry up to date with its file, its folder and its owner;
      # emit when the page would see a difference. The owner is probed when
      # asked (+probe+), when the entry believes it has one (to see it go),
      # and when its folder changed (a new owner.lock, a bridge.json).
      def refresh(id, probe: false)
        entry = @sessions[id]
        path = Session.session_file(id, state_dir: @state_dir)
        stat = begin
          File.stat(path)
        rescue SystemCallError
          nil
        end
        return drop(id) if stat.nil?

        stamp = [stat.mtime, stat.size]
        changed = false
        dir = Session.session_dir(id, state_dir: @state_dir)
        dir_stamp = dir_mtime(dir)
        # The folder changing re-reads the file too: a stop is a marker file
        # there (Session::STOPPED_FILE), not a change to the session file.
        if stamp != entry.stamp || dir_stamp != entry.dir_stamp
          session = Session.summary_from_file(path)
          # Corrupt, or missing a field: not a session, as Session.list has it.
          # A `chi scratch` session is never shown.
          return drop(id) if session.nil? || session.scratch

          # Looked up once per parse (a git call for a session saved before
          # the field), never per tick.
          session.project_root = session.project_root(cache: @root_cache)
          entry.session = session
          entry.stamp = stamp
          changed = true
        end
        if dir_stamp != entry.dir_stamp
          entry.dir_stamp = dir_stamp
          changed = true
        end
        owner = probe || changed || entry.owner ? owner_of(id) : entry.owner
        live = live_stamp(owner, dir)
        live_changed = live != entry.live
        return unless changed || live_changed

        entry.owner = owner
        entry.live = live
        summary = @left_tasks.reading(id, root: entry.session.working_directory.to_s, shown: entry.summary&.dig(:running_tasks)) do |left|
          SessionSummary.build(entry.session, owner: owner, session_dir: dir, registry: hub_registry, left_tasks: left,
                                              compat_version: @installed || VERSION, schedule_marks: @schedule_marks[id])
        end
        entry.summary_of = entry.session
        # A new worker (pid) or a new Bridge for the same session is an
        # event for the page even when the summary reads the same: it
        # reconnects its stream on it.
        return if summary == entry.summary && !live_changed

        # Archived, unarchived or continuing another link: only the session's
        # own folder or file changed (#scan_files may see nothing), and a
        # schedule's target may be another link now. #touch too.
        @schedule_marks_folder_changed = true if chain_moved?(entry.summary, summary)
        entry.summary = summary
        emit("session", session: summary)
      end

      # The registry kept across scans (HostRegistry.current, built again
      # when config.yml's hosts: changed): every session's ctx_pct may need
      # its llm_context budget resolved, and the registry's config read is
      # what would otherwise repeat per scan and per session; a host added
      # or a window changed while chi web runs is picked up on the next
      # refresh of a card.
      def hub_registry = HostRegistry.current

      def chain_moved?(before, after)
        before && (before[:archived] != after[:archived] || before[:continues] != after[:continues])
      end

      def drop(id)
        entry = @sessions.delete(id)
        @left_tasks.forget(id)
        emit("session_gone", id: id) if entry&.summary
      end

      def owner_of(id)
        @manager.session_owner(id, state_dir: @state_dir)
      rescue StandardError
        nil
      end

      def dir_mtime(dir)
        File.stat(dir).mtime
      rescue SystemCallError
        nil
      end

      # A change of worker is a change even when `owner` reads "worker"
      # both times: the pid, or the Bridge's start time, tells them apart.
      def live_stamp(owner, dir)
        return nil unless owner

        { pid: owner.pid, kind: owner.kind, bridge_started_at: bridge_started_at(dir, owner) }
      end

      # The Live worker's start (the owner already read is the one the link answers by).
      def bridge_started_at(dir, owner)
        link = WorkerLink.resolve(dir, unlink: false, owner: owner)
        link.live? ? link.started_at : nil
      end

      def emit(type, data)
        @seq += 1
        event = Event.new(type: type, seq: @seq, data: data)
        @subscribers.dup.each do |handle|
          handle.call(event)
        rescue StandardError => e
          Log.warn(:web, "hub_subscriber_failed", error: e.class.name, msg: e.message)
        end
      end
    end
  end
end
