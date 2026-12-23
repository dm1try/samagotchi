# frozen_string_literal: true

require_relative "../cancellation_controller"

module Samagotchi
  class Worker
    # The stop of the shell command (`!cmd`) that runs: the loop runs it
    # inside #run, and a Bridge thread's #stop (POST command/stop) cancels it
    # when it names that command; a signal to the worker cancels whichever
    # runs (#cancel_running). Its own flag, never the turn's: a turn that
    # starts right after can't be hit. The id and the flag change under one
    # small lock, never the event log's.
    class ShellStop
      def initialize
        @mutex = Mutex.new
        @command_id = nil
        @cancellation = nil
      end

      # @yield [CancellationController] cancelled once #stop names +command_id+,
      #   or by #cancel_running; its reason says which
      def run(command_id)
        cancellation = CancellationController.new
        @mutex.synchronize do
          @command_id = command_id
          @cancellation = cancellation
        end
        yield cancellation
      ensure
        @mutex.synchronize { @command_id = @cancellation = nil }
      end

      # @return [Boolean] false: +command_id+ isn't the command that runs
      def stop(command_id)
        @mutex.synchronize do
          return false if @cancellation.nil? || @command_id != command_id

          @cancellation.cancel!(:command_stopped)
          true
        end
      end

      # Cancel whichever command runs: a signal's, which names none.
      # @param reason [Symbol] ToolNames::Execute::STOPPED_BY's
      # @return [Boolean] whether one runs
      def cancel_running(reason)
        @mutex.synchronize do
          return false if @cancellation.nil?

          @cancellation.cancel!(reason)
          true
        end
      end

      # @return [Boolean] whether +command_id+ runs and its stop was asked for
      def stopping?(command_id)
        @mutex.synchronize { !@cancellation.nil? && @command_id == command_id && @cancellation.cancelled? }
      end
    end
  end
end
