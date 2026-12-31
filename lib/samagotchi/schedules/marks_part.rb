# frozen_string_literal: true

require_relative "../log"
require_relative "busy_part"
require_relative "history_part"

module Samagotchi
  class Schedules
    # What a session's page says about the schedules waiting on it (chi web's
    # notice strip under the session bar, the card's ⏸ schedule badge):
    # .session_marks, every enabled schedule by its resolved target
    # (ProtectionPart#waiting_by_target, the reader the Stop sheet's
    # #waiting_on reads too), which the session hub caches; .shown_marks,
    # the ones the page shows for one session, classified so the page never
    # matches words. A skip is classified by its row's code
    # (HistoryPart), by its words only for a row an older chi wrote.
    module MarksPart
      # A mark's kinds: the session is stopped (the page's own sentence), a
      # chain skipped for an open terminal or tab (BusyPart::OPEN_TAB), or
      # another skip, its words as recorded.
      KINDS = %w[stopped open_tab other].freeze
      # The history rows that are outcomes of a firing or of the tick that
      # fires it (HistoryPart writes them; the owner's enabled, disabled and
      # edited rows are none). A mark describes the newest one: its skips
      # stand only while it is a skip.
      OUTCOME_STATUSES = %w[skipped failed fired missed].freeze

      def self.included(base) = base.extend(ClassMethods)

      module ClassMethods
        # The session hub's read: one lenient, quiet read of the store and one
        # session listing (none when no schedule is enabled), or the hub's
        # own rows given (+sessions+: no listing, no archive read). It never
        # raises: a store that doesn't read is no marks and no log line (as
        # .waiting_on), a chain walk that fails one warn line and no marks.
        # @param state_dir [String, nil] the sessions' directory
        # @param sessions [Array<SessionChain::Links::Row>, nil] every session
        #   (archived ones too) as the caller holds them; nil lists the dir
        # @return [Hash{String => Array<Hash>}] session id → its marks, the
        #   earliest due first: {id:, title:, skips:, max_skips:, reason:
        #   (the newest skipped row's words while skips > 0, else nil),
        #   open_tab:, stopped_skip: (that skip was for a stop)}. skips is
        #   what the page shows: the entry's skips while its newest outcome
        #   row (OUTCOME_STATUSES) is a skip — or it has none yet — 0 after
        #   a failure, a fire or a miss, which supersede them (the counters
        #   go on counting for max_skips), and 0 while the session waits for
        #   the owner's answer (BusyPart::WAITING_ANSWER). A schedule whose firing is in
        #   flight (ScheduleDisplay's "firing") is marked as the Stop sheet
        #   names it (#waiting_on), with skips 0: it is running, so the page
        #   shows it only while its session is stopped.
        def session_marks(state_dir: nil, sessions: nil)
          new(state_dir: state_dir).session_marks(sessions: sessions)
        rescue StandardError => e
          Log.warn(:worker, "schedule_marks_unreadable", error: e.class.name, msg: e.message)
          {}
        end

        # The marks one session's page shows: every one while the session
        # is stopped (each firing skips), else the ones whose newest outcome
        # is a skip, but not for a stop that is over (the next tick runs it).
        # Without the volatile fields, so a summary built twice compares equal.
        # @param marks [Array<Hash>, nil] .session_marks' for the session
        # @param stopped [Boolean] every firing on the session skips as
        #   stopped now (BusyPart.stop_holds?: the stop marker, read fresh by
        #   the caller, Web::SessionSummary)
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

      # @param sessions [Array<SessionChain::Links::Row>, nil] .session_marks'
      # @return [Hash{String => Array<Hash>}] .session_marks' answer
      def session_marks(sessions: nil)
        list = entries(quiet: true)
        links = sessions && !list.empty? ? links_now(sessions: sessions) : nil
        waiting_by_target(list, links: links).transform_values { |waiting| waiting.map { |entry| mark_of(entry) } }
      end

      private

      def mark_of(entry)
        rows = HistoryPart.rows(entry.history)
        # The page describes the newest outcome, not the count: a skip
        # stands as the skips it is, a failure, a fire or a miss supersedes
        # them (0 the page shows; the counters go on counting for
        # max_skips). An entry with no outcome row yet never attempted a
        # firing: its skips stand. A firing in flight is running: 0. A skip
        # that waits for the owner's answer counted nothing, and the open
        # question is on the page itself: 0.
        outcome = newest_outcome(rows)
        in_flight = entry.firing_since || entry.pending_session_id
        stands = outcome.nil? || (outcome[:status] == "skipped" && outcome[:code] != BusyPart::WAITING_ANSWER)
        skips = !in_flight && stands ? entry.skips.to_i : 0
        skip = skips.positive? ? newest_skip(rows) : nil
        { id: entry.id, title: entry.title, skips: skips, max_skips: entry.max_skips, reason: skip&.dig(:detail),
          open_tab: skip_kind(skip) == :open_tab, stopped_skip: skip_kind(skip) == :stopped }
      end

      # What a skipped row was for: :stopped, :open_tab or :other, by its
      # code (BusyPart::STOP_CODES, BusyPart::OPEN_TAB); a row an older chi
      # wrote without one by its words (BUSY_WORDS[:stopped], OPEN_TAB_WORDS).
      # nil for no row.
      def skip_kind(row)
        return nil if row.nil?

        code = row[:code]
        if code
          return :stopped if BusyPart::STOP_CODES.include?(code)

          return code == BusyPart::OPEN_TAB ? :open_tab : :other
        end
        return :stopped if row[:detail] == BusyPart::BUSY_WORDS[:stopped]

        row[:detail] == BusyPart::OPEN_TAB_WORDS ? :open_tab : :other
      end

      # The newest outcome row (OUTCOME_STATUSES), the owner's rows
      # (HistoryPart: enabled, disabled, edited) ignored; nil when there are
      # none.
      def newest_outcome(rows)
        rows.reverse.find { |row| OUTCOME_STATUSES.include?(row[:status]) }
      end

      # The newest skipped row (the newest row may be an edit or a missed
      # occurrence).
      def newest_skip(rows)
        rows.reverse.find { |row| row[:status] == "skipped" }
      end
    end
  end
end
