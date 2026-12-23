# frozen_string_literal: true

require_relative "../client_id"
require_relative "../speaker"
require_relative "../tool_names"
require_relative "../turn_origin"
require_relative "job"
require_relative "stop_result"
require_relative "tasks"

module Samagotchi
  class RunningNow
    # The running turn, and the tool calls it runs now as its parts.
    class Turn
      PREFIX = "turn:"
      # A tool call's own id: a part of the turn, with no stop of its own.
      STEP_PREFIX = "step:"

      # Tools that wait for another session, by what their row's params name.
      SESSION_WAITS = [ToolNames::Delegate::NAME, ToolNames::DelegateResult::NAME, ToolNames::AskSession::NAME].freeze
      # The id a tool row's params start with (ToolActivity.tool_activity_params):
      # a task_wait's id="…", a session tool's session="…".
      TASK_PARAM = /\Aid="([\w-]+)"/
      SESSION_PARAM = /\Asession="([\w-]+)"/
      private_constant :SESSION_WAITS, :TASK_PARAM, :SESSION_PARAM

      # @param current    [#call] → Hash, nil: the turn in progress
      #   (Bridge::TurnAccumulator#current_turn)
      # @param running    [#call] → whether a turn runs (TurnState#running?)
      # @param controller [#call] → CancellationController, nil: the running
      #   turn's (TurnState#controller)
      # @param cancel     [#call] (reason, turn_id) → true, false or
      #   :turn_mismatch (TurnState#cancel!)
      # @param now        [#call] → Time
      def initialize(current:, running:, controller:, cancel:, now: -> { Time.now })
        @current = current
        @running = running
        @controller = controller
        @cancel = cancel
        @now = now
      end

      # The turn, then each tool call it runs now (parent: the turn), however
      # short: elapsed_ms lets a list leave out one that just began. None
      # between turns, and none for the hooks that run after a turn's end.
      # @return [Array<Job>]
      def jobs
        turn = @current.call
        return [] unless turn

        id = "#{PREFIX}#{turn[:turn_id]}"
        steps = Array(turn[:parts]).select { |part| part[:kind] == "tool" && part[:status] == "running" }
                                   .map { |part| step(part, turn[:turn_id], id) }
        [turn_job(turn, id, question_wait(turn[:pending_question]) || steps.filter_map(&:waits_for).first), *steps]
      end

      # Cancel the running turn.
      # @param turn_id [String, nil] only while it is that turn; nil cancels
      #   whichever runs
      # @param reason [Symbol] the caller's (Bridge::CANCEL_REASONS)
      # @return [StopResult]
      def stop(turn_id = nil, reason: :manual)
        return StopResult.new(outcome: :not_running) unless @running.call && @controller.call

        # The turn state compares the id to the running turn's under its lock.
        case @cancel.call(reason, turn_id)
        when :turn_mismatch then StopResult.new(outcome: :turn_mismatch)
        when false, nil then StopResult.new(outcome: :cancel_failed)
        else StopResult.new(outcome: :requested)
        end
      end

      private

      # A turn with no id (an older event) can't be named, so it gets no stop:
      # a stop without one would hit whichever turn runs by then.
      def turn_job(turn, id, waits_for)
        origin = TurnOrigin.of(turn[:origin])
        step = Array(turn[:parts]).reverse_each.find { |part| part[:iteration] }
        prompt = turn[:prompt].to_s
        Job.new(id: id, backend: :thread, actor: Speaker.sender_author(turn[:author] || origin.author) || origin.source,
                label: prompt.strip.empty? ? "Turn" : "Turn: #{prompt}", state: @controller.call&.cancelled? ? :stopping : :running,
                elapsed_ms: Job.elapsed_ms(turn[:at], now: @now.call), blocks: :message, waits_for: waits_for,
                stop: !turn[:turn_id].nil?, step: step && step[:iteration])
      end

      def step(part, turn_id, parent)
        # An execute's row is its command (its view's, whole: params cut it), as
        # a task's is, not the model's description, which is its title.
        command = part.dig(:view, :command) if part[:tool] == ToolNames::Execute::NAME
        words = [command, part[:title], part[:params], part[:tool]].find { |text| !text.to_s.strip.empty? }
        Job.new(id: "#{STEP_PREFIX}#{turn_id}:#{part[:iteration]}.#{part[:call_index]}",
                backend: part[:tool] == ToolNames::Execute::NAME ? :process : :thread, actor: "model",
                label: words, elapsed_ms: part[:elapsed_ms], parent: parent, blocks: :turn,
                waits_for: tool_wait(part), tool: part[:tool])
      end

      # What a tool call that only waits waits for. A new delegate's id isn't
      # known while its call runs, nor the session behind an ask's token.
      def tool_wait(part)
        params = part[:params].to_s
        case part[:tool]
        when ToolNames::TaskWait::NAME
          id = params[TASK_PARAM, 1]
          id && "#{Tasks::PREFIX}#{id}"
        when *SESSION_WAITS
          id = params[SESSION_PARAM, 1]
          unnamed = part[:tool] == ToolNames::AskSession::NAME ? "session" : "delegate"
          id ? "session:#{id}" : unnamed
        end
      end

      # A pending question: the user's answer, or the parent session's when it
      # was passed up (QuestionDesk#annotate; string keys after a load).
      def question_wait(question)
        return nil unless question

        relayed = question[:relayed_to]
        # both-keys: a nested hash, symbols when made and strings after a reload
        relayed ? "relay:#{relayed[:parent_id] || relayed["parent_id"]}" : "answer"
      end
    end
  end
end
