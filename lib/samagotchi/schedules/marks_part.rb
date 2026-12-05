# frozen_string_literal: true

require_relative "../log"
require_relative "busy_part"
require_relative "history_part"

module Samagotchi
  class Schedules
    # What a session's page says about the schedules waiting on it (chi web's
    # notice strip under the session bar, the card's ⏸ schedule badge):
    # .session_marks, every enabled schedule by its resolved target
    # (#target_of, as the tick and #waiting_on resolve it), which the session
    # hub caches; .shown_marks, the ones the page shows for one session,
    # classified so the page never matches words.
    module MarksPart
      # A mark's kinds: the session is stopped (the page's own sentence), a
      # chain skipped for an open terminal or tab (BusyPart::OPEN_TAB_WORDS),
      # or another skip, its words as recorded.
      KINDS = %w[stopped open_tab other].freeze
      # The history rows that are outcomes of a firing or of the tick that
      # fires it (HistoryPart writes them; the owner's enabled, disabled and
      # edited rows are none). A mark describes the newest one: its skips
      # stand only while it is a skip.
      OUTCOME_STATUSES = %w[skipped failed fired missed].freeze

      def self.included(base) = base.extend(ClassMethods)

      module ClassMethods
        # The session hub's read: one lenient, quiet read of the store and one
        # session listing (none when no schedule is enabled). It never
        # raises: a store that doesn't read is no marks and no log line (as
        # .waiting_on), a chain walk that fails one warn line and no marks.
        # @param state_dir [String, nil] the sessions' directory
        # @return [Hash{String => Array<Hash>}] session id → its marks, the
        #   earliest due first: {id:, title:, skips:, max_skips:, reason:
        #   (the newest skipped row's words while skips > 0, else nil),
        #   open_tab:, stopped_skip: (that skip was for a stop)}. skips is
        #   what the page shows: the entry's skips while its newest outcome
        #   row (OUTCOME_STATUSES) is a skip — or it has none yet — 0 after
        #   a failure, a fire or a miss, which supersede them (the counters
        #   go on counting for max_skips). A schedule whose firing is in
        #   flight (ScheduleDisplay's "firing") is running, not waiting:
        #   none, though its skips reset only when it settles.
        def session_marks(state_dir: nil)
          new(state_dir: state_dir).session_marks
        rescue StandardError => e
          Log.warn(:worker, "schedule_marks_unreadable", error: e.class.name, msg: e.message)
          {}
        end

        # The marks one session's page shows: every one while the session
        # is stopped (each firing skips), else the ones whose newest outcome
        # is a skip, but not for a stop that is over (the next tick runs it).
        # Without the volatile fields, so a summary built twice compares equal.
        # @param marks [Array<Hash>, nil] .session_marks' for the session
        # @param stopped [Boolean] the session's status is stopped
        # @return [Array<Hash>] {id:, title:, skips:, max_skips:, kind:
        #   (KINDS), reason: (kind "other" only, else nil)}
        def shown_marks(marks, stopped:)
          Array(marks).filter_map do |mark|
            next unless stopped || (mark[:skips].to_i.positive? && !mark[:stopped_skip])

            kind = if stopped then "stopped"
                   elsif mark[:open_tab] then "open_tab"
                   else "other"
                   end
            { id: mark[:id], title: mark[:title], skips: mark[:skips], max_skips: mark[:max_skips], kind: kind,
              reason: kind == "other" ? mark[:reason] : nil }
          end
        end
      end

      # @return [Hash{String => Array<Hash>}] .session_marks' answer
      def session_marks
        list = entries(quiet: true).reject { |entry| entry.firing_since || entry.pending_session_id }
        return {} if list.empty?

        links = links_now
        list.each_with_object({}) do |entry, marks|
          target = target_of(entry, links).first
          (marks[target] ||= []) << mark_of(entry) if target
        end
      end

      private

      def mark_of(entry)
        rows = HistoryPart.rows(entry.history)
        # The page describes the newest outcome, not the count: a skip
        # stands as the skips it is, a failure, a fire or a miss supersedes
        # them (0 the page shows; the counters go on counting for
        # max_skips). An entry with no outcome row yet never attempted a
        # firing: its skips stand.
        outcome = newest_outcome(rows)
        skips = outcome.nil? || outcome == "skipped" ? entry.skips.to_i : 0
        reason = skips.positive? ? newest_skip_words(rows) : nil
        { id: entry.id, title: entry.title, skips: skips, max_skips: entry.max_skips, reason: reason,
          open_tab: reason == BusyPart::OPEN_TAB_WORDS, stopped_skip: reason == BusyPart::BUSY_WORDS[:stopped] }
      end

      # The newest outcome row's status (OUTCOME_STATUSES), the owner's rows
      # (HistoryPart: enabled, disabled, edited) ignored; nil when there are
      # none.
      def newest_outcome(rows)
        rows.reverse.find { |row| OUTCOME_STATUSES.include?(row[:status]) }&.dig(:status)
      end

      # The newest skipped row's words (the newest row may be an edit or a
      # missed occurrence).
      def newest_skip_words(rows)
        rows.reverse.find { |row| row[:status] == "skipped" }&.dig(:detail)
      end
    end
  end
end
