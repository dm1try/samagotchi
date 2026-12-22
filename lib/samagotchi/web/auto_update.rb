# frozen_string_literal: true

require "rubygems/version"
require "time"
require_relative "../background_thread"
require_relative "../config"
require_relative "../installed_versions"
require_relative "../log"
require_relative "../version"
require_relative "auto_update_record"

module Samagotchi
  module Web
    # With update.auto: install, installs the release UpdateCheck found when
    # no turn runs anywhere, and tells the owner's phone how it went. Its own
    # thread beside the checker; every POLL it takes the next step, so what
    # stops it (a turn, another operation) only delays it.
    #
    # The gate: the install isn't blocked (a checkout, Bundler, an unwritable
    # gem dir), no update operation runs, no session's turn runs or waits on
    # a question (`chi update` merges shipped bundles that live workers
    # read), and the release isn't one this already failed on (one automatic
    # try per release: the Update button or a newer release tries again).
    #
    # With update.restart: idle (the default) the install is followed by:
    # 1. the stale workers, only those idle and quiet for QUIET seconds (the
    #    worker still refuses atomically when it isn't);
    # 2. chi web itself, once no operation and no turn runs: a preflight
    #    (the newest chi must start and say its version) first, then the
    #    exec. The restarted chi web's own AutoUpdate sees phase `web`,
    #    counts the workers once more and says "chi updated": the process
    #    that survives is the one that speaks, and that proves it is up.
    # 3. the workers still left, tried again each step, by the same rule,
    #    until none is left or RETRY_FOR has passed since the install (in
    #    whichever chi web is up: `workers` before its restart, `retrying`
    #    after). "chi updated" doesn't wait for them, nothing more is said of
    #    them, and `retrying` holds no next release back: its install takes
    #    the workers over in a run of its own.
    # A preflight that fails leaves chi web as it is and says so.
    # update.restart: never stops after the install.
    #
    # A newer chi installed some other way (a terminal's `chi update`, inside
    # update.min_age_hours or not) is adopted: once it has settled and the
    # gate is open, it gets a run from step 1 on. One run per version here
    # too, so a restart that didn't take isn't tried again.
    #
    # The page offers no restart buttons for a run that will do them itself.
    # It offers them again when this says so (SessionHub#auto_offer_restart):
    # a run on record for the version ended with chi web still older, or
    # something held it for HELD_FOR, a forgotten question or a long turn.
    # The trying goes on behind that offer.
    #
    # The run's record (AutoUpdateRecord) lives in update_check.json
    # (UpdateCheck#save_auto), so a chi web restart finds it. See
    # docs/architecture.md.
    class AutoUpdate
      # Seconds between steps, and before the first (the checker's first
      # check is at 30).
      POLL = 300
      FIRST = 60
      # The first step of a chi web restarted by this run (it only has to finish).
      FIRST_RESTARTED = 5
      # A worker restarts unattended only when its session was idle and quiet
      # this long (someone may be about to type), by its updated_at.
      QUIET = 600
      # The workers a run couldn't restart are tried again this long.
      RETRY_FOR = 24 * 3600
      # The phases a run is still on its way through; no next install starts.
      OPEN_PHASES = %w[installed workers web].freeze
      # The phase after "chi updated" while workers are left.
      RETRYING = "retrying"
      # A newer chi seen installed is adopted only this long after: `chi update`
      # installs the gem first and merges the bundles after, and this
      # doesn't look at its lock (UpdateLock). In practice the next POLL.
      SETTLE = 60
      # How long a newer installed chi may wait for its restart before the page
      # offers the buttons again.
      HELD_FOR = 3600
      # How long stop waits for the thread: long enough for a preflight
      # (Server::PREFLIGHT_TIMEOUT, 20 s; a healthy one takes about a
      # second) to end on its own, so a stop never abandons one mid-way.
      STOP_WAIT = 25

      # @param hub [SessionHub]
      # @param ops [UpdateOps]
      # @param check [UpdateCheck] the answer and the record
      # @param auto [String] update.auto
      # @param restart [String] update.restart (idle or never)
      # @param preflight [#call, nil] `(version) → nil | String`: whether the
      #   newest chi starts (nil result), or why not (nil: no check)
      # @param clock [#call] the Time now
      # @param poll [Numeric] seconds between steps
      def initialize(hub:, ops:, check:, auto: Config.get("update.auto"), restart: Config.get("update.restart"),
                     preflight: nil, clock: -> { Time.now }, poll: POLL, first: FIRST)
        @hub = hub
        @ops = ops
        @check = check
        @auto = auto
        @restart = restart
        @preflight = preflight
        @clock = clock
        @poll = poll
        @first = first
        @wakeup = Queue.new
        @thread = nil
        @stopped = false
        @seen = nil
      end

      def start
        return self unless @auto == "install"
        return self if @thread&.alive?

        @stopped = false
        @thread = BackgroundThread.start("auto-update", area: :web, kind: :loop) { run_loop }
        self
      end

      def stop
        @stopped = true
        @wakeup << :stop
        thread = @thread
        @thread = nil
        thread&.join(STOP_WAIT)
        nil
      end

      # One look at what to do next (the thread's step; specs call it).
      def step
        return unless @auto == "install"

        note_installed
        record = @check.auto_state
        return carry_on(record) if record && OPEN_PHASES.include?(record.phase)

        retry_left(record) if record&.phase == RETRYING
        return if @ops.blocked_reason || @ops.running? || busy_turn?

        version = @check.available
        return install(version) if version && !@check.auto_failed?(version) && !tried?(version)

        adopt_installed
      end

      private

      def run_loop
        wait = restarted? ? FIRST_RESTARTED : @first
        until @stopped
          break if @wakeup.pop(timeout: wait) == :stop

          guarded_step
          wait = @poll
        end
      end

      # A step that raises (a full disk, a hub hiccup) is taken again at the
      # next poll: it only delays the run, and never ends the thread.
      def guarded_step
        step
      rescue StandardError => e
        Log.exception(:web, "auto_update_failed", e)
      end

      # A run that this chi web's start finds on its way to the web restart.
      def restarted?
        @check.auto_state&.phase == "web"
      end

      # This release's run is already on record (installed, or given up on).
      def tried?(version)
        @check.auto_state&.version == version
      end

      # A turn runs, or a question waits for its answer, in any session.
      def busy_turn?
        @hub.snapshot.any? do |summary|
          summary[:status] == "running" || !summary[:pending_question].nil?
        end
      end

      # What is installed, ahead of every gate: since when a newer chi is, and
      # whether the page should offer the restarts for it. A chi web restart
      # starts the clock over, and finds a closed run's offer again here.
      def note_installed
        installed = @hub.refresh_installed
        return @seen = nil unless InstalledVersions.newer?(installed)

        now = @clock.call
        @seen = [installed, now] unless @seen&.first == installed
        @hub.auto_offer_restart(installed) if closed_run?(installed) || now - @seen.last >= HELD_FOR
      end

      # A run on record for +version+ that is over, with chi web still older.
      def closed_run?(version)
        record = @check.auto_state
        !record.nil? && record.version == version && !OPEN_PHASES.include?(record.phase)
      end

      # A newer chi this didn't install, settled: a run of its own from here.
      # The terminal's table already told what `chi update` merged or left behind.
      def adopt_installed
        return unless @restart == "idle" && @seen

        installed, seen_at = @seen
        now = @clock.call
        return if tried?(installed) || now - seen_at < SETTLE

        Log.info(:web, "auto_update_adopted", version: installed, from: VERSION)
        carry_on(save(AutoUpdateRecord.new(version: installed, from: VERSION, at: now.iso8601, phase: "installed")))
      end

      def install(version)
        Log.info(:web, "auto_update_start", version: version, from: VERSION)
        result = @ops.install(version, wait: true, auto: true)
        return Log.info(:web, "auto_update_deferred", version: version, why: result) if result.is_a?(Symbol)

        rows = result.rows
        record = AutoUpdateRecord.new(version: version, from: VERSION, at: @clock.call.iso8601, kept: files_in(rows, "kept"),
                                      merged: files_in(rows, "merged"), phase: "installed")
        if result.done?
          Log.info(:web, "auto_update_installed", version: version, kept: record.kept.size, merged: record.merged.size)
          installed(record)
        else
          failed(record, rows)
        end
      end

      # Installed. With restart: never the phone is told and the owner's
      # toast and idle exit carry chi web and the workers over; else the
      # restarts follow, here and now when nothing holds them.
      def installed(record)
        return carry_on(save(record)) unless @restart == "never"

        save(record.with(phase: "done", pushed: true))
        @hub.publish_notice(kind: "installed", version: record.version, kept: record.kept.size, merged: record.merged.size)
      end

      # The next step of a run on record.
      def carry_on(record)
        case record.phase
        when "installed", "workers"
          # Restarted by hand on the way (the page's offer): nothing left to exec.
          InstalledVersions.newer?(record.version) ? workers_then_web(record) : finish(record)
        when "web" then finish(record)
        end
      end

      def workers_then_web(record)
        return if @ops.running?

        record = restart_workers(record) if record.phase == "installed" || record.left_to_try?(@clock.call, RETRY_FOR)
        return unless record

        restart_web(record)
      end

      # A pass over the stale workers that are idle and quiet; the counts
      # add up over passes. nil when another operation took the turn. Only a
      # run's first pass shows on the page regardless: the later ones come
      # every POLL, for up to RETRY_FOR, and show only when a worker restarts.
      def restart_workers(record)
        result = @ops.restart_workers(wait: true, auto: true, select: quiet_filter, quiet: record.phase != "installed")
        return if result.is_a?(Symbol)

        states = result.rows.map { |row| row["state"] }
        restarted = states.count("restarted")
        # The first pass moves the run on; a later one keeps its phase, so a
        # finish cut short here finishes, rather than restarting chi web again.
        phase = record.phase == "installed" ? "workers" : record.phase
        save(record.with(phase: phase, restarted: record.restarted + restarted, left: states.size - restarted))
      end

      # Idle and quiet: no turn, no question, untouched for QUIET seconds.
      def quiet_filter
        summaries = @hub.snapshot.to_h { |summary| [summary[:id], summary] }
        now = @clock.call
        lambda do |worker|
          summary = summaries[worker.session_id]
          next false unless summary && summary[:status] == "idle" && summary[:pending_question].nil?

          touched = parse_time(summary[:updated_at])
          !touched.nil? && now - touched >= QUIET
        end
      end

      def parse_time(value)
        Time.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end

      # chi web itself, once no turn runs anywhere and the newest chi is
      # known to start. The record says `web` before the exec: the process
      # that comes up finishes the run.
      def restart_web(record)
        return if busy_turn?

        problem = @preflight&.call(record.version)
        # Stopped meanwhile (chi web is shutting down): no exec, no record
        # of one; the next start takes it up again.
        return if @stopped
        return restart_failed(record, problem, "auto_restart_preflight_failed") if problem

        save(record.with(phase: "web"))
        Log.info(:web, "auto_update_restart", version: record.version)
        case (answer = @ops.restart_web)
        when :started then nil
        when :busy then save(record.with(phase: "workers"))
        else restart_failed(record, "chi web can't restart itself here (#{answer})", "auto_restart_refused")
        end
      end

      def restart_failed(record, detail, event)
        Log.warn(:web, event, version: record.version, detail: detail)
        save(record.with(phase: "failed", detail: detail, pushed: true))
        @hub.auto_offer_restart(record.version)
        @hub.publish_notice(kind: "restart_failed", version: record.version, detail: detail)
      end

      # In the restarted chi web: on the version, the workers counted once
      # more, "chi updated" said.
      def finish(record)
        if Gem::Version.new(VERSION) < Gem::Version.new(record.version)
          return restart_failed(record, "chi web came back on #{VERSION}", "auto_restart_wrong_version")
        end

        @hub.scan
        record = restart_workers(record) || record
        Log.info(:web, "auto_update_done", version: record.version, restarted: record.restarted, left: record.left)
        save(record.with(phase: record.left_to_try?(@clock.call, RETRY_FOR) ? RETRYING : "done", pushed: true))
        @hub.publish_notice(kind: "updated", version: record.version, kept: record.kept.size, merged: record.merged.size,
                            restarted: record.restarted, left: record.left)
      end

      # After "chi updated": another pass over the workers left, until none is
      # or RETRY_FOR is over. The time is looked at first, so a pass that keeps
      # raising or being refused still ends the run.
      def retry_left(record)
        return close_retry(record) if @restart == "never" || !record.left_to_try?(@clock.call, RETRY_FOR)
        return if @ops.running?

        record = restart_workers(record)
        close_retry(record) if record && !record.left.positive?
      end

      def close_retry(record)
        Log.info(:web, "auto_update_retry_done", version: record.version, restarted: record.restarted, left: record.left)
        save(record.with(phase: "done"))
      end

      # The record first, then the telling: a save that raises takes the step
      # again at the next poll, and the owner hears it once.
      def save(record)
        @check.save_auto(record)
        record
      end

      def failed(record, rows)
        row = rows.find { |candidate| candidate["failed"] } || rows.first || {}
        detail = row["status"].to_s.lines.first.to_s.strip
        Log.warn(:web, "auto_update_failed_install", version: record.version, detail: detail)
        gem_installed = rows.any? { |candidate| candidate["component"] == "chi (gem)" && !candidate["failed"] }
        @check.save_auto(record.with(phase: "failed", detail: detail, pushed: true), failed: record.version)
        @hub.auto_offer_restart(record.version)
        @hub.publish_notice(kind: "failed", version: record.version, detail: detail.empty? ? nil : detail,
                            installed: gem_installed)
      end

      def files_in(rows, field)
        rows.flat_map { |row| Array(row[field]).map(&:to_s) }.uniq
      end
    end
  end
end
