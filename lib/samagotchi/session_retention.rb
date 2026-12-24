# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "session"
require_relative "analytics_file"
require_relative "archive_store"
require_relative "worker_presence"
require_relative "starting_marker"
require_relative "config"
require_relative "log"
require_relative "model_profile"
require_relative "session_manager"
require_relative "session_messages"
require_relative "session_protection"
require_relative "session_transition"
require_relative "system_one/runs"

module Samagotchi
  # Which sessions go: `chi sessions prune` / `clean` (.prune) and the lazy
  # sweep chi web runs at most once a day (.sweep_if_due). Age
  # (session.retention_days), count (session.max_count, counting only the
  # sessions that stay), statuses kept (session.keep_status), sessions left
  # empty (SessionManager.discardable?, an hour on), leftover scratch
  # sessions and skeleton-only directories; a session with a live owner, or
  # whose worker is being started (StartingMarker), always stays. The lazy
  # sweep also takes the message generations a rewrite replaced past
  # STRAY_GRACE (SessionMessages.sweep_strays), in every session dir,
  # archived included.
  module SessionRetention
    # The session.retention_days / max_count / keep_status defaults.
    DEFAULT_RETENTION_DAYS = 14
    DEFAULT_MAX_COUNT = 500
    # status is turn state; a live owner (the prune alive_check) is what
    # protects a session in use, so no status is kept by default: a
    # "running" left by a crashed worker must not keep it forever.
    DEFAULT_KEEP_STATUS = [].freeze

    # How long a session may sit empty before the sweep takes it: its
    # worker deletes it as it leaves, so the sweep only catches
    # those killed first (a reboot, kill -9).
    EMPTY_GRACE_SECONDS = 3600

    # The settings (or the caller's flags) applied, with live owners kept and
    # sessions left empty an hour taken (unless session.keep_empty).
    # @return [Hash] { deleted: [ids], kept: [ids], skipped: [ids] }
    def self.prune(state_dir: nil, days: nil, max_count: nil, keep_status: nil, dry_run: false, test_only: false,
                   any_age: false)
      sd = state_dir || Session.default_state_dir
      days = resolve_days(days)
      max_count = resolve_max_count(max_count)
      keep_status = resolve_keep_status(keep_status)
      discard = SessionManager.discard_empty?
      default_model = discard ? (begin ModelProfile.required_model_name(nil) rescue nil end) : nil
      result = apply(
        state_dir: sd,
        days: days,
        max_count: max_count,
        keep_status: keep_status,
        dry_run: dry_run,
        test_only: test_only,
        any_age: any_age,
        alive_check: ->(sid) { owned?(sid, sd) },
        empty_check: discard ? ->(sid) { left_empty?(sid, state_dir: sd, default_model: default_model) } : nil
      )
      result[:deleted].concat(prune_orphan_dirs(sd, dry_run: dry_run, days: days)) if discard && !test_only
      result
    end

    # Someone holds the session's owner lock (a worker, a one-turn run).
    private_class_method def self.owned?(session_id, state_dir)
      WorkerPresence.read(session_id, state_dir: state_dir,
                                      owner: OwnerLock.for_session(session_id, state_dir: state_dir)).owned?
    end

    private_class_method def self.left_empty?(session_id, state_dir:, default_model:)
      path = Session.session_file(session_id, state_dir: state_dir)
      Time.now - File.mtime(path) > EMPTY_GRACE_SECONDS &&
        SessionManager.discardable?(session_id, state_dir: state_dir, default_model: default_model)
    rescue SystemCallError
      false
    end

    # Directories with no session file and nothing but the skeleton, nobody
    # owning them: a one-shot killed before its first save, or a worker woken
    # just as its session was discarded. Also, once older than +days+
    # (session.retention_days: the age a saved session goes at; 0 keeps
    # them), one holding the skeleton and an analytics.json with turns
    # (SessionManager.analytics_only_dir?): what a session whose file went
    # left behind; nothing reads it without the file. Removed as a delete removes
    # (SessionManager.remove_files: every SESSION_STATE_STORES store), which
    # reads the owner lock, the starting marker and #orphan_dir? again under
    # that lock: a worker or a start that took the session since the check,
    # or a session file or content written meanwhile, keeps it.
    # @return [Array<String>] their ids
    private_class_method def self.prune_orphan_dirs(state_dir, dry_run:, days:)
      return [] unless Dir.exist?(state_dir)

      window = days.to_i.positive? ? days.to_i * 86_400 : nil
      removed = Dir.children(state_dir).filter_map do |name|
        dir = File.join(state_dir, name)
        path = File.join(state_dir, "#{name}#{SessionPaths::FILE_EXT}")
        next unless Session.valid_id?(name) && File.directory?(dir)
        next unless Time.now - File.mtime(dir) > EMPTY_GRACE_SECONDS && orphan_dir?(path, dir, window)
        next if owned?(name, state_dir) || starting?(name, state_dir)

        unless dry_run
          policy = SessionManager::RunningTasks::Policy.stop(by: "retention")
          gone = unheld(name, state_dir) do
            SessionManager.remove_files(name, path, dir, state_dir: state_dir, purge_runs: false,
                                                         still: -> { orphan_dir?(path, dir, window) }, running_tasks: policy)
          end
          SessionManager::RunningTasks.log_automatic!(policy)
          next unless gone
        end
        name
      rescue SessionManager::DeleteRefused, SystemCallError
        nil
      end
      SessionManager.purge_removal_stores(removed, state_dir: state_dir) unless dry_run
      removed
    end

    # No session file, and a folder holding only the skeleton, or (+window+
    # seconds given) the skeleton and an analytics.json with turns not
    # written for +window+ (the file's own age: the sweep's transition hold makes
    # continue.lock in the folder). Not the skeleton's age: read again under the
    # owner lock, whose file the lock may have just made.
    private_class_method def self.orphan_dir?(path, dir, window)
      return false if File.exist?(path)
      return true if SessionManager.empty_session_dir?(dir)

      !window.nil? && SessionManager.analytics_only_dir?(dir) &&
        Time.now - File.mtime(AnalyticsFile.path(dir)) > window
    rescue SystemCallError
      false
    end

    # A worker is being started for it (every spawn marks it, a new
    # session's before its file is saved): no owner yet doesn't mean nobody
    # runs it.
    private_class_method def self.starting?(session_id, state_dir)
      StartingMarker.fresh?(session_id, state_dir: state_dir)
    end

    # The block under +session_id+'s transition lock held exclusively
    # (kind :delete, one try, before the owner lock the removal takes): a
    # transition or an arrival holding it now (a continue, a delete, a
    # send's shared hold) keeps the session for a later sweep.
    # @return [Boolean] whether the block ran
    private_class_method def self.unheld(session_id, state_dir)
      SessionTransition.exclusive([session_id], kind: :delete, state_dir: state_dir, deadline: 0) do
        yield
        true
      end
    rescue SessionTransition::Busy
      false
    end

    # Being started or owned now (+alive_check+, when given, reads the owner).
    private_class_method def self.held?(session_id, state_dir, alive_check)
      starting?(session_id, state_dir) || alive_check&.call(session_id) == true
    rescue StandardError
      true
    end

    # Lazy sweep guard: runs prune at most once per SWEEP_INTERVAL_HOURS
    # (session.sweep_interval_hours).
    MARKER = ".last_retention"
    SWEEP_INTERVAL_HOURS = 24
    # A sweep that comes this long after the last one more likely means a
    # wrong clock than a chi web that was off, and a wrong clock makes every
    # session look expired. Half of the default 14 days of age: a clock that
    # jumped far enough to empty the list is always seen.
    IMPLAUSIBLE_GAP_SECONDS = 7 * 86_400

    def self.sweep_if_due(state_dir: nil)
      sd = state_dir || Session.default_state_dir
      return unless Dir.exist?(sd)

      hours = Samagotchi::Config.get("session.sweep_interval_hours").to_i
      interval = (hours.positive? ? hours : SWEEP_INTERVAL_HOURS) * 3600
      marker = File.join(sd, MARKER)
      if File.exist?(marker)
        age = Time.now - File.mtime(marker)
        return postponed_round(marker, age) if implausible_gap?(age, interval)
        return if age < interval
      end
      result = begin
        prune(state_dir: sd)
      rescue SessionProtection::Unreadable => e
        skipped_round(sd, e)
      end
      sweep_strays(sd)
      sweep_runs(sd)
      FileUtils.touch(marker)
      return nil if result.nil?

      if result[:deleted].any?
        stops = result[:tasks_stopped].to_i
        suffix = stops.positive? ? "; stopped #{stops} background tasks" : ""
        Log.info(:worker, "retention_pruned", echo: "[retention] pruned #{result[:deleted].size} sessions (kept #{result[:kept].size})#{suffix}", deleted: result[:deleted].size, kept: result[:kept].size)
      end
      result
    rescue StandardError => e
      Log.warn(:worker, "retention_failed", echo: "[retention] sweep failed: #{e.class}: #{e.message}", error: e.class.name)
      nil
    end

    # Whether +age+ (seconds since the last sweep, by the computer's clock)
    # says the clock is wrong, or was at the last sweep: too long ago, or
    # ahead of now by more than one interval. A slow
    # session.sweep_interval_hours gets twice its interval, so it still sweeps.
    private_class_method def self.implausible_gap?(age, interval)
      age > [IMPLAUSIBLE_GAP_SECONDS, interval * 2].max || age < -interval
    end

    # Everything a sweep takes is aged by the clock, so none of it runs: the
    # marker is written anew and the round one interval later sweeps as usual.
    private_class_method def self.postponed_round(marker, age)
      FileUtils.touch(marker)
      days = (age.abs / 86_400).round(1)
      last = age.negative? ? "#{days} days in the future" : "#{days} days ago"
      Log.warn(:worker, "retention_postponed", msg: "the last sweep was #{last}: the clock may be wrong, nothing deleted", gap_s: age.round)
      nil
    end

    # A protector's store doesn't read: no session is deleted this round,
    # logged once (the next try is at the next interval, the marker touched
    # as for a sweep that ran); the parts that ask no protector still run
    # (the skeleton-only dirs here, the saved runs after).
    private_class_method def self.skipped_round(state_dir, error)
      Log.warn(:worker, "retention_skipped", msg: error.message)
      prune_orphan_dirs(state_dir, dry_run: false, days: resolve_days(nil)) if SessionManager.discard_empty?
      nil
    end

    # System 1's saved runs last as long as sessions, by day file. Never a
    # reason the session sweep fails.
    private_class_method def self.sweep_runs(state_dir)
      SystemOne::Runs.sweep_at(File.dirname(state_dir))
    rescue StandardError => e
      Log.warn(:worker, "retention_runs_failed", echo: "[retention] saved runs: #{e.class}: #{e.message}", error: e.class.name)
    end

    # The message generations a rewrite replaced past STRAY_GRACE
    # (SessionMessages.sweep_strays): a session whose last save was a
    # rewrite (a continue's head and copy, an archived chain) is never
    # saved again for a save's own sweep to take them, and a worker's idle
    # exit doesn't run for an archived one. Every session dir here,
    # archived included (their files stay beside the live ones); the
    # generation the metadata names and one younger than the grace are
    # kept, the save's own sweep's contract. Never a reason the sweep
    # fails.
    private_class_method def self.sweep_strays(state_dir)
      Dir.children(state_dir).each do |name|
        path = File.join(state_dir, "#{name}#{SessionPaths::FILE_EXT}")
        next unless Session.valid_id?(name) && File.exist?(path)

        SessionMessages.sweep_strays(path)
      rescue StandardError # one session's oddity never stops the others
        nil
      end
    rescue StandardError => e
      Log.warn(:worker, "retention_strays_failed", echo: "[retention] stray generations: #{e.class}: #{e.message}", error: e.class.name)
    end

    # The caller's value (a sessions prune flag) or session.retention_days.
    private_class_method def self.resolve_days(val)
      return val.to_i if !val.nil? && val.to_s.strip != ""

      Samagotchi::Config.get("session.retention_days").to_i
    end

    private_class_method def self.resolve_max_count(val)
      return val.to_i if !val.nil? && val.to_s.strip != ""

      Samagotchi::Config.get("session.max_count").to_i
    end

    # A comma list of statuses never pruned; "" keeps none.
    private_class_method def self.resolve_keep_status(val)
      raw = !val.nil? && val.to_s.strip != "" ? val.to_s : Samagotchi::Config.get("session.keep_status").to_s
      raw.split(",").map(&:strip).reject(&:empty?)
    end

    # Apply the retention policy to the sessions on disk.
    #
    # Only deletes when the json file exists — orphan dirs without json are never removed.
    # Honors keep_status and live-worker guard.
    # A session is kept only if it is NOT expired by age AND within max_count;
    # either expiry or overflow triggers deletion (unless protected).
    #
    # +empty_check+ (id → Boolean) marks a session left empty: it goes
    # whatever its age and the count (.prune).
    #
    # +any_age+ makes every session eligible, whatever its age and the
    # count (`chi sessions clean` with no --days: test runs are throwaway).
    #
    # A scratch session nobody owns (its terminal and worker were killed) goes whatever its
    # age, its status and the count; +test_only+ takes it too.
    #
    # A session whose worker is being started (StartingMarker, fresh) stays,
    # whatever it is, and takes no count slot: its worker may not have taken
    # the owner lock yet.
    #
    # +max_count+ counts the sessions that stay: one deleted whatever its
    # place (scratch, left empty, expired, +any_age+) takes no slot.
    #
    # Archived sessions are not in Session.list, so they are neither deleted nor
    # counted. One unarchived is aged from when it was unarchived, if later.
    #
    # @return [Hash] { deleted: [ids], kept: [ids], skipped: [ids] }
    def self.apply(state_dir: Session.default_state_dir, days: DEFAULT_RETENTION_DAYS, max_count: DEFAULT_MAX_COUNT,
                   keep_status: DEFAULT_KEEP_STATUS, dry_run: false, test_only: false, alive_check: nil,
                   empty_check: nil, any_age: false, now: Time.now)
      protected_ids = SessionProtection.protected_ids(state_dir: state_dir)
      keep_status = Array(keep_status).map(&:to_s)
      # Fetch all sessions sorted newest-first for count logic
      all = Session.list(state_dir: state_dir, sort: "updated_at", order: "desc")
      # Filter test_only if requested
      if test_only
        all = all.select { |session| session.test_run || session.scratch }
      end

      cutoff = days.to_i.positive? ? now - (days.to_i * 86_400) : nil
      max = max_count.to_i

      deleted = []
      kept = []
      skipped = []
      purge_ids = []
      tasks_stopped = 0
      passed_over = 0

      all.each_with_index do |session, idx|
        path = File.join(state_dir, "#{session.id}#{SessionPaths::FILE_EXT}")
        # Only when json present
        unless File.exist?(path)
          skipped << session.id
          next
        end

        if protected_ids.include?(session.id)
          kept << session.id
          next
        end

        # Protected by keep_status
        if keep_status.include?(session.status.to_s) && !session.scratch
          kept << session.id
          next
        end

        # Protected by live worker
        if alive_check
          begin
            if alive_check.call(session.id)
              kept << session.id
              next
            end
          rescue StandardError
            nil
          end
        end

        # Being started (a resume, a new or scratch session): its worker
        # takes the owner lock in a moment. Kept, it takes no count slot.
        if starting?(session.id, state_dir)
          kept << session.id
          passed_over += 1
          next
        end

        left_empty = begin
          empty_check&.call(session.id)
        rescue StandardError
          false
        end

        # Determine expiry and overflow
        expired = false
        if cutoff
          begin
            updated = Time.iso8601(session.updated_at.to_s)
          rescue ArgumentError
            updated = File.mtime(path) rescue now
          end
          unarchived = ArchiveStore.unarchived_at(Session.session_dir(session.id, state_dir: state_dir))
          updated = unarchived if unarchived && unarchived > updated
          expired = updated < cutoff
        end

        # A session deleted whatever its place (scratch, left empty,
        # expired, any_age) takes no max_count slot: the count is of the
        # sessions ahead that stay.
        overflow = max.positive? && idx - passed_over >= max
        passed_over += 1 if expired || left_empty || any_age || session.scratch

        # retain forever when both disabled
        if max.zero? && cutoff.nil? && !left_empty && !any_age && !session.scratch
          kept << session.id
          next
        end

        # If neither expired nor overflow, keep
        unless expired || overflow || left_empty || any_age || session.scratch
          kept << session.id
          next
        end

        # Eligible for deletion
        if dry_run
          deleted << session.id
        # Looked at again right before its files go (the list was read
        # once, at the start): resumed or taken by a worker since, it stays.
        elsif held?(session.id, state_dir, alive_check)
          kept << session.id
        elsif protected_ids.include?(session.id)
          kept << session.id
        else
          policy = SessionManager::RunningTasks::Policy.stop(by: "retention")
          begin
            # Under its transition lock (held: kept) and the owner lock, the
            # start read again (as a delete).
            gone = unheld(session.id, state_dir) do
              SessionManager.remove_files(session.id, path, File.join(state_dir, session.id), state_dir: state_dir,
                                          purge_runs: false, running_tasks: policy)
            end
            (gone ? deleted : kept) << session.id
            purge_ids << session.id if gone
          rescue SessionManager::DeleteRefused
            kept << session.id
          rescue StandardError
            skipped << session.id
          ensure
            SessionManager::RunningTasks.log_automatic!(policy)
            tasks_stopped += policy.tally.stopped.size
          end
        end
      end

      SessionManager.purge_removal_stores(purge_ids, state_dir: state_dir)
      { deleted: deleted, kept: kept, skipped: skipped, tasks_stopped: tasks_stopped }
    end
  end
end
