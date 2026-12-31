# frozen_string_literal: true

require "time"
require_relative "../log"
require_relative "../session"
require_relative "../turn_outcome"
require_relative "../worker_link"
require_relative "busy_part"
require_relative "prune_part"

module Samagotchi
  class Schedules
    # An accepted firing whose turn has not settled (docs/scheduling.md,
    # "Skip, not failure"): what each tick makes of it, by the turn's own
    # outcome, a question it waits on and the window it has
    # (HistoryPart#finish_pending writes the entry of one that settled).
    module PendingPart
      PENDING_MIN_SECONDS = 10 * 60
      PENDING_MAX_SECONDS = 6 * 60 * 60
      # What a pending firing says while its turn waits for the owner's answer.
      WAITING_TURN = "turn is waiting for an answer"

      private

      # In this order: the reply (fired), then a question this firing started
      # and the turn has not ended before (waits as long as a live worker holds
      # it, else "no outcome" once expired), then the settled turn (fired when
      # it completed), then expiry. A turn a live worker settled is not held by
      # a question still open: a turn ends after its own questions close, so
      # that one is another's (an anytime command's card). A session that is
      # gone or whose file is damaged fails.
      # @return [Outcome] fired, failed, or pending with the entry to store
      def resolve_pending(entry, now)
        session = Session.load(entry.pending_session_id, state_dir: @state_dir)
        dir = Session.session_dir(entry.pending_session_id, state_dir: @state_dir)
        result = TurnOutcome.for(session, entry.pending_turn_id, session_dir: dir)
        return Outcome.new(id: entry.id, title: entry.title, status: "fired", detail: result.detail, entry: entry) if result.replied

        question = open_question(session)
        if question_started?(question, entry) && !question_after_turn?(question, result.turn)
          live = answerable?(dir)
          if live && result.turn.nil?
            return still_pending(entry.with(waiting_seen_at: now.utc.iso8601, last_result: WAITING_TURN), WAITING_TURN)
          end
          return pending_expired?(entry, now) ? no_outcome(entry) : still_pending(entry, WAITING_TURN) unless live
        end

        if result.turn
          return Outcome.new(id: entry.id, title: entry.title, status: result.completed? ? "fired" : "failed",
                             detail: config_failure_words(result, session) || result.detail, entry: entry, code: result.code)
        end

        return no_outcome(entry) if pending_expired?(entry, now)

        detail = "waiting for turn #{entry.pending_turn_id}"
        still_pending(entry.last_result == WAITING_TURN ? entry.with(last_result: detail) : entry, detail)
      rescue Session::NotFound
        Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "session gone", entry: entry)
      rescue *DAMAGED => e
        # This schedule's failure, never the tick's: the others go on.
        Log.warn(:worker, "schedule_session_damaged", sid: entry.pending_session_id, id: entry.id, msg: e.message)
        Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "session file damaged", entry: entry)
      end

      # Whether the session's worker can still take an answer: a live one, or
      # a newer chi's (WorkerLink::Skew: this chi can't drive it, but its turn
      # runs on and its own chi web or terminal answers the card). Not one
      # that is leaving (its Bridge is closed), nor one still starting (it
      # drops the question the worker before it saved).
      def answerable?(dir)
        case WorkerLink.resolve(dir, unlink: false)
        when WorkerLink::Live, WorkerLink::Skew then true
        else false
        end
      end

      def still_pending(entry, detail)
        Outcome.new(id: entry.id, title: entry.title, status: "pending", detail: detail, entry: entry)
      end

      def no_outcome(entry) = Outcome.new(id: entry.id, title: entry.title, status: "failed", detail: "no outcome", entry: entry)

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

      # The window counts from the firing, or from the last tick that saw the
      # turn wait for an answer: the answer gives the turn its whole window.
      def pending_expired?(entry, now)
        return true unless entry.firing_since

        since = [Time.iso8601(entry.firing_since), waiting_seen(entry)].compact.max
        since + pending_window(entry) <= now
      rescue ArgumentError
        true
      end

      def waiting_seen(entry)
        entry.waiting_seen_at && Time.iso8601(entry.waiting_seen_at.to_s)
      rescue ArgumentError
        nil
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
