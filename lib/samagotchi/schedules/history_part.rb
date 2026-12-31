# frozen_string_literal: true

require_relative "busy_part"

module Samagotchi
  class Schedules
    # The run history (docs/scheduling.md, `chi schedule show`): each entry
    # keeps its last HISTORY_MAX outcomes in `history`, newest last, rows
    # {at:, status:, detail:, session_id:, code:}: detail the words (shown),
    # code the reason as a code (Outcome#code), present only where one is
    # known; a reader classifies by the code, by the words only for a row
    # an older chi wrote without it (docs/architecture.md, "Codes beside
    # words"). One writer per status, each
    # appending once per event:
    #   skipped, failed — #skipped / #failed (the helpers, never their
    #     callers), and #run_now's refusal of a disabled entry (no counters);
    #     a budget turn-off is that row, its detail "disabled: <reason>"; a
    #     session waiting for the owner's answer is one row for the whole
    #     wait (#waiting_skip)
    #   fired — #finish_pending (a firing that settles) and #record's "fired"
    #   missed — #reschedule
    #   enabled, disabled — #change (the owner's; never a budget turn-off)
    #   edited — #edit, its detail the changed fields
    # A pending firing writes no row: it is not an outcome yet.
    module HistoryPart
      HISTORY_MAX = 20
      # A detail is clipped to this many characters (an exception's message
      # or a turn's reason can be long): with the row's other fields (~120
      # bytes) an entry's history stays under about 20 × 320 bytes, 6.4 KB.
      DETAIL_MAX = 200
      # The failed turns' codes (TurnOutcome#code) that no retry fixes: the
      # host refused the key, or doesn't serve the session's model. Such a
      # failure turns a schedule off at once (#failed,
      # NoticesPart#budget_turned_off?), its words naming the model, the host
      # and the fix (NoticesPart#config_failure_words); a flaky one
      # (connection, a 5xx, a timeout) keeps the max_failures budget.
      # The fire path's own configuration failure joins them: a chain
      # continue whose model check can't resolve a model for the new link
      # (ModelProfile::MissingModel, Schedules#fire_chain) — no retry fixes
      # it either, so it turns a recurring entry off at its first failure,
      # its words naming the session's model and the fix
      # (Schedules#model_missing_words).
      MODEL_MISSING = "model_missing"
      CONFIG_FAILURES = (%w[auth model_not_served] + [MODEL_MISSING]).freeze

      # The rows as JSON hands them back (string keys) or as written (symbol
      # keys): symbol keys, non-rows dropped.
      # @return [Array<Hash>]
      def self.rows(value)
        Array(value).filter_map { |row| row.transform_keys(&:to_sym) if row.is_a?(Hash) }
      end

      private

      # A pending firing that settled (+outcome+: fired or failed), as its entry.
      def finish_pending(entry, outcome, now: @clock.call)
        if outcome.status == "fired"
          settled = entry.with(firing_since: nil, firing_token: nil, due_was: nil, pending_session_id: nil, pending_turn_id: nil,
                               waiting_seen_at: nil, last_result: outcome.detail, failures: 0, skips: 0)
          with_history(settled, "fired", outcome.detail, at: now, session_id: entry.pending_session_id)
        else
          updated = failed(entry, outcome.detail, now: now, code: outcome.code).with(due_was: nil, waiting_seen_at: nil)
          entry.recurrence[:kind] == "date" ? updated.with(enabled: false) : updated
        end
      end

      # #skipped for a check's :skip, else #failed.
      def skipped_or_failed(entry, kind, reason, now, code)
        kind == :skip ? skipped(entry, reason, now: now, code: code) : failed(entry, reason, now: now, code: code)
      end

      # +code+: the skip's reason as a code (Outcome#code), kept on its row.
      def skipped(entry, reason, now: @clock.call, code: nil)
        return waiting_skip(entry, reason, now: now, code: code) if code == BusyPart::WAITING_ANSWER

        skips = entry.skips + 1
        within_budget = skips < entry.max_skips
        updated = entry.with(skips: skips, firing_since: nil, firing_token: nil, pending_session_id: nil, pending_turn_id: nil,
                             last_result: within_budget ? "skipped" : "disabled: #{reason}",
                             enabled: within_budget && (entry.enabled || entry.recurrence[:kind] == "date"))
        recorded(entry, updated, "skipped", reason, now, code: code)
      end

      # A skip while the session waits for the owner's answer
      # (BusyPart::WAITING_ANSWER): no counter moves and no budget is checked,
      # so the schedule stays on until the answer. One row for a whole wait:
      # its `at` says since when.
      def waiting_skip(entry, reason, now:, code:)
        updated = entry.with(firing_since: nil, firing_token: nil, pending_session_id: nil, pending_turn_id: nil, last_result: reason,
                             enabled: entry.enabled || entry.recurrence[:kind] == "date")
        session_id = entry.pending_session_id || entry.head
        last = HistoryPart.rows(entry.history).last
        return updated if last && last[:code] == code && last[:session_id] == session_id

        with_history(updated, "skipped", reason, at: now, session_id: session_id, code: code)
      end

      # +code+: the failure's reason as a code (Outcome#code), kept on its
      # row; one of CONFIG_FAILURES turns a recurring entry off at once.
      def failed(entry, reason, now: @clock.call, code: nil)
        failures = entry.failures + 1
        within_budget = failures < entry.max_failures && !CONFIG_FAILURES.include?(code.to_s)
        updated = entry.with(failures: failures, firing_since: nil, firing_token: nil, pending_session_id: nil,
                             pending_turn_id: nil, last_result: reason,
                             enabled: within_budget && (entry.enabled || entry.recurrence[:kind] == "date"))
        recorded(entry, updated, "failed", reason, now, code: code)
      end

      # A skip's or a failure's row (+before+ the call, +after+ it), and the
      # disabled notice when this call turned the entry off by its budget.
      # Its session: the pending firing's, else the head.
      def recorded(before, after, status, reason, now, code: nil)
        off = budget_turned_off?(before, after, status, code&.to_s)
        noticed = with_disabled_notice(before, after, status, reason, now, code&.to_s)
        with_history(noticed, status, off ? "disabled: #{reason}" : reason, at: now,
                                                                            session_id: before.pending_session_id || before.head,
                                                                            code: code)
      end

      # +entry+ with one row more, the oldest dropped past HISTORY_MAX. A
      # nil +code+ writes no code key (a row as an older chi wrote it).
      def with_history(entry, status, detail, at:, session_id: nil, code: nil)
        clipped = detail.nil? ? nil : detail.to_s[0, DETAIL_MAX]
        row = { at: at.utc.iso8601, status: status, detail: clipped, session_id: session_id }
        row[:code] = code.to_s unless code.nil?
        entry.with(history: (HistoryPart.rows(entry.history) + [row]).last(HISTORY_MAX))
      end
    end
  end
end
