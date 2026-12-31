# frozen_string_literal: true

require "time"
require_relative "../log"
require_relative "../session"
require_relative "../turn_outcome"

module Samagotchi
  class Schedules
    # An accepted firing whose turn has not settled (docs/scheduling.md,
    # "Skip, not failure"): what each tick makes of it, by the turn's own
    # outcome, a question it waits on and the window it has
    # (HistoryPart#finish_pending writes the entry of one that settled).
    module PendingPart
      PENDING_MIN_SECONDS = 10 * 60
      PENDING_MAX_SECONDS = 6 * 60 * 60

      private

      def pending_detail(entry)
        session = Session.load(entry.pending_session_id, state_dir: @state_dir)
        question = session.pending_question
        return "turn is waiting for an answer" if question_started?(question, entry)

        "waiting for turn #{entry.pending_turn_id}"
      rescue Session::NotFound, *DAMAGED
        "waiting for turn #{entry.pending_turn_id}"
      end

      # In this order: the reply (fired), then a question this firing started
      # and the turn has not ended before (waits, or "no outcome" once
      # expired), then the settled turn (fired when it completed), then
      # expiry. A session that is gone or whose file is damaged fails.
      def resolve_pending(entry, now)
        session = Session.load(entry.pending_session_id, state_dir: @state_dir)
        result = TurnOutcome.for(session, entry.pending_turn_id,
                                 session_dir: Session.session_dir(entry.pending_session_id, state_dir: @state_dir))
        return Outcome.new(id: entry.id, title: entry.title, status: "fired", detail: result.detail, entry: entry) if result.replied

        question = session.pending_question
        if question_started?(question, entry) && !question_after_turn?(question, result.turn)
          return nil unless pending_expired?(entry, now)

          return Outcome.new(id: entry.id, title: entry.title, status: "failed",
                             detail: "no outcome", entry: entry)
        end

        if result.turn
          return Outcome.new(id: entry.id, title: entry.title, status: result.completed? ? "fired" : "failed",
                             detail: config_failure_words(result, session) || result.detail, entry: entry, code: result.code)
        end

        return Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "no outcome", entry: entry) if
          pending_expired?(entry, now)

        nil
      rescue Session::NotFound
        Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "session gone", entry: entry)
      rescue *DAMAGED => e
        # This schedule's failure, never the tick's: the others go on.
        Log.warn(:worker, "schedule_session_damaged", sid: entry.pending_session_id, id: entry.id, msg: e.message)
        Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "session file damaged", entry: entry)
      end

      def question_after_turn?(question, turn)
        return false unless question&.created_at && turn&.ended_at

        Time.iso8601(question.created_at) > Time.iso8601(turn.ended_at)
      rescue ArgumentError
        false
      end

      def question_started?(question, entry)
        return false unless question&.created_at && entry.firing_since

        Time.iso8601(question.created_at) >= Time.iso8601(entry.firing_since)
      rescue ArgumentError
        false
      end

      def pending_expired?(entry, now)
        return true unless entry.firing_since

        Time.iso8601(entry.firing_since) + pending_window(entry) <= now
      rescue ArgumentError
        true
      end

      def pending_window(entry)
        seconds = case entry.recurrence[:kind]
                  when "every"
                    self.class.interval_seconds(entry.recurrence[:interval])
                  when "weekday"
                    # Weekly intervals exceed the cap; for run-now, due_was may
                    # equal next_due and cannot represent that interval.
                    PENDING_MAX_SECONDS
                  end
        (seconds || PENDING_MAX_SECONDS).clamp(PENDING_MIN_SECONDS, PENDING_MAX_SECONDS)
      rescue ArgumentError, TypeError
        PENDING_MAX_SECONDS
      end
    end
  end
end
