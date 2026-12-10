# frozen_string_literal: true

require_relative "../session"
require_relative "../bridge/now_line"

module Samagotchi
  module Web
    # Where a session stands, in one line: the session cards' line 2 (the
    # summary's `now`, SessionSummary). Owner only: the hub's events and
    # GET /api/sessions carry it, never a push (Push::Attention names its
    # fields) nor a non-owner's read.
    #
    #   {phase: "waiting", text, kind, at}: its open question (the file's
    #     pending_question: its first line, or an approval's tool and command)
    #   {phase: "running", text, tool, at}: the running turn's step
    #     (Bridge::NowLine, while its Bridge is up); text nil: "working"
    #     (before the first tool, a worker without now.json, a one-turn run)
    #   {phase: "done", text, at}: the last turn's answer, first sentence
    #     (now.json's, only for the turn last_turn names)
    #   {phase: "failed" | "canceled", text, at}: how the last turn ended
    #     (its error kind; the hook that stopped it)
    #   nil: none of these (the card keeps its recap or first message)
    #
    # Every value comes from the files, never the clock: the hub compares
    # summaries with ==, so an unchanged line sends no event.
    module SessionNow
      module_function

      # @param session [Session]
      # @param session_dir [String] the session's folder
      # @param up [Boolean] its Bridge is up (SessionSummary's bridge_up)
      # @param status [String] the status the summary shows
      # @return [Hash, nil]
      def line(session, session_dir:, up:, status:)
        waiting(session, up) || running_or_done(session, session_dir, up, status)
      end

      # The line once an open question is answered, before the worker saves
      # again (SessionHub#resolve_question): working while the turn runs,
      # else none (the next save says the rest).
      # @param status [String] the summary's status
      # @return [Hash, nil]
      def answered(status)
        status == Session::STATUS_RUNNING ? { phase: "running", text: nil, tool: nil, at: nil } : nil
      end

      def waiting(session, up)
        pending = session.pending_question
        return nil unless up && pending&.id

        kind = pending.kind.to_s
        text = kind == "approval" ? approval_text(pending.approval) : nil
        text ||= Bridge::NowLine.cut(pending.question.to_s.strip.lines.first)
        { phase: "waiting", text: text, kind: kind.empty? ? "question" : kind, at: pending.created_at }
      end

      # "approve: execute `rake db:reset`": the tool and what it acts on.
      def approval_text(approval)
        return nil unless approval.is_a?(Hash)

        get = ->(key) { approval[key] || approval[key.to_s] }
        tool = (get.call(:acts_as) || get.call(:tool)).to_s
        return nil if tool.empty?

        target = [get.call(:command), *Array(get.call(:paths)), get.call(:label)].map { |v| v.to_s.strip }.find { |v| !v.empty? }
        Bridge::NowLine.cut(target ? "approve: #{tool} `#{target}`" : "approve: #{tool}")
      end

      def running_or_done(session, session_dir, up, status)
        saved = Bridge::NowLine.read(session_dir)
        if status == Session::STATUS_RUNNING
          step = saved if up && saved&.dig(:phase) == Bridge::NowLine::RUNNING
          return { phase: "running", text: step&.dig(:text), tool: step&.dig(:tool), at: step&.dig(:at) }
        end
        ended(session.last_turn, saved)
      end

      def ended(last, saved)
        return nil unless last

        case last.outcome
        when "completed"
          done = saved if saved&.dig(:phase) == Bridge::NowLine::DONE && saved[:ended_at] == last.ended_at.to_s
          done && { phase: "done", text: done[:text], at: last.ended_at }
        # The error kind in words ("rate limit"); a cancel names only the hook
        # that stopped it (a reason is a code: manual, ctrl_c, new_turn).
        when "failed" then { phase: "failed", text: last.error_kind&.tr("_", " "), at: last.ended_at }
        when "canceled" then { phase: "canceled", text: last.stopped_by, at: last.ended_at }
        end
      end
      private_class_method :waiting, :approval_text, :running_or_done, :ended
    end
  end
end
