# frozen_string_literal: true

require_relative "../task_transcript"

module Samagotchi
  class Bridge
    # The routes that stop something that runs (Bridge::ROUTES). Each reads
    # the request and answers in its own words; the stop itself is its
    # RunningNow source's. Mixed into Bridge (#parse_json, #fetched, @engine,
    # @accumulator, @session_id, @running_turn, @running_shell, @running_tasks).
    module StopRoutes
      # Cancel reasons a client may name (the web sends user, an attached TUI
      # ctrl_c, a session stop session_stopped: SessionManager.stop_session);
      # anything else is :manual, so client input never mints symbols.
      CANCEL_REASONS = %w[manual user ctrl_c session_stopped].freeze

      private

      # Cancel the active turn on this session's engine, if any. With a
      # turn_id only that turn; clients that send none (older ones) cancel
      # whichever runs. 202 cancel_requested, 409 turn_mismatch,
      # cancel_failed or not_running.
      # Returns [headers, status, body].
      def handle_cancel(_session_id, body)
        # Optional reason from JSON body
        reason = :manual
        turn_id = nil
        if body && !body.strip.empty?
          parsed = parse_json(body)
          r = parsed.is_a?(Hash) ? (fetched(parsed, "reason") || fetched(parsed, "cancellation_reason")) : nil
          reason = CANCEL_REASONS.include?(r.to_s.strip) ? r.to_s.strip.to_sym : :manual
          turn_id = fetched(parsed, "turn_id").to_s.strip if parsed.is_a?(Hash)
          turn_id = nil if turn_id && turn_id.empty?
        end

        case @running_turn.stop(turn_id, reason: reason).outcome
        when :requested then [{}, 202, { status: "cancel_requested", session_id: @session_id, reason: reason.to_s }]
        when :turn_mismatch
          [{}, 409, { error: "turn_mismatch", detail: "the running turn is not the one named", session_id: @session_id }]
        when :cancel_failed then [{}, 409, { error: "cancel_failed", detail: "could not cancel", session_id: @session_id }]
        else [{}, 409, { error: "not_running", detail: "no active turn to cancel", session_id: @session_id }]
        end
      end

      # POST /session/:id/tasks/stop {task_id}: stop a background task as the
      # user (RunningNow::Tasks#stop); a task_wait on it returns, and
      # the turn goes on. Only a task this conversation created: records in
      # tmp/tasks are shared by every session in the cwd. Those are in the
      # saved conversation, or, created in the running turn, only in the
      # accumulator's task_create parts. 200 {status, stop_reason, task_id},
      # 404 task_not_found, 409 not_running (it already ended), 409
      # not_verified (chi can't confirm its process is the task's: nothing is
      # signalled; no status when its record can't be read), 400 no id.
      # Answers once the task is gone: up to STOP_GRACE_SEC.
      def handle_task_stop(_session_id, body)
        parsed = parse_json(body)
        task_id = (fetched(parsed, "task_id") if parsed.is_a?(Hash)).to_s.strip
        return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "task_id required" }] if task_id.empty?

        result = @running_tasks.stop(task_id)
        record = result.record
        case result.outcome
        when :stopped then [{}, 200, { status: record.status, stop_reason: record.stop_reason, task_id: task_id }]
        when :not_running then [{}, 409, { error: "not_running", status: record.status, task_id: task_id }]
        when :not_verified then [{}, 409, { error: "not_verified", status: record&.status, task_id: task_id }.compact]
        when :failed then [{}, 500, { error: "bridge_error", detail: result.error }]
        else [{}, 404, { error: "task_not_found", task_id: task_id }]
        end
      end

      # POST /session/:id/command/stop {command_id}: stop the shell command
      # (`!cmd`) that runs, only the one named. 202 stop_requested: its output
      # so far comes with its command_ran; 409 not_running (it ended, waits, or
      # is another command); 400 no id; 501 for a worker with no such stop,
      # whatever the body. Never a turn's (#handle_cancel).
      def handle_command_stop(_session_id, body)
        return [{}, 501, { error: "commands_unavailable" }] unless @running_shell.stoppable?

        parsed = parse_json(body)
        command_id = (fetched(parsed, "command_id") if parsed.is_a?(Hash)).to_s.strip
        return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "command_id required" }] if command_id.empty?

        unless @running_shell.stop(command_id).outcome == :requested
          return [{}, 409, { error: "not_running", command_id: command_id }]
        end

        [{}, 202, { status: "stop_requested", command_id: command_id }]
      end

      # The tasks this session started: its history's (created_ids_in) and
      # this turn's rows, a task_create's or an execute handed over at its
      # limit (only after its HANDED_OVER line: its output can print a
      # "task_id:" line of its own).
      def own_task_ids
        running = Array(@accumulator.current_turn&.dig(:parts)).filter_map do |part|
          TaskTranscript.created_id(part[:tool], part[:output]) if part[:kind] == "tool"
        end
        TaskTranscript.created_ids_in(@engine.messages_checkpoint) | running
      end
    end
  end
end
