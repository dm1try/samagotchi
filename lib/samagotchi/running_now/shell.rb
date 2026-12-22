# frozen_string_literal: true

require_relative "../client_id"
require_relative "../log"
require_relative "../speaker"
require_relative "job"
require_relative "stop_result"

module Samagotchi
  class RunningNow
    # The shell command (`!cmd`) the worker's loop runs, between turns: one
    # at a time, and the next message waits for it.
    class Shell
      PREFIX = "command:"

      # @param running  [#call] → Hash, nil: {command_id:, client_id:, line:,
      #   author:, at:} (Bridge::TurnAccumulator#running_command)
      # @param stop     [#call, nil] (command_id) → whether that command ran
      #   and was told to stop (Worker::ShellStop#stop); nil: a host with no
      #   such stop
      # @param stopping [#call, nil] (command_id) → whether its stop was
      #   asked for (Worker::ShellStop#stopping?)
      # @param now      [#call] → Time
      def initialize(running:, stop: nil, stopping: nil, now: -> { Time.now })
        @running = running
        @stop = stop
        @stopping = stopping
        @now = now
      end

      # @return [Boolean] whether this worker can stop one at all
      def stoppable? = !@stop.nil?

      # @return [Array<Job>] none or one
      def jobs
        command = @running.call
        return [] unless command

        id = command[:command_id]
        [Job.new(id: "#{PREFIX}#{id}", backend: :process,
                 actor: Speaker.sender_author(command[:author]) || ClientId.origin(command[:client_id]),
                 label: command[:line], state: @stopping&.call(id) ? :stopping : :running,
                 elapsed_ms: Job.elapsed_ms(command[:at], now: @now.call), blocks: :message, stop: stoppable?)]
      end

      # Stop the command +id+ (raw), only while it is the one that runs. Its
      # output so far comes with its command_ran.
      # @return [StopResult]
      def stop(id)
        return StopResult.new(outcome: :unavailable) unless stoppable?
        return StopResult.new(outcome: :not_running) unless @stop.call(id)

        Log.info(:bridge, "command_stop", command_id: id)
        StopResult.new(outcome: :requested)
      end
    end
  end
end
