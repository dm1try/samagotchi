# frozen_string_literal: true

require_relative "../failure_run"
require_relative "../log"

module Samagotchi
  class Bridge
    module AcceptLoop
      ACCEPT_BACKOFF_SECONDS = 0.5
      # How long Bridge#stop waits for the loop to end.
      ACCEPT_JOIN_SECONDS = 2

      private

      def accept_loop
        failures = FailureRun.new(area: :bridge, event: "accept_loop_failed")
        loop do
          break if stopped? || @server.closed?

          begin
            begin
              rs, = IO.select([@server, @wake_reader], nil, nil, 0.5)
            rescue IOError
              break
            end

            next unless rs
            break if rs.include?(@wake_reader)

            client =
              begin
                @server.accept
              rescue IOError, Errno::EBADF
                break
              end

            connection =
              begin
                Thread.new { handle_connection(client) } # thread-ok: tracked in @connection_threads and counted by open_streams
              rescue StandardError
                client.close
                raise
              end
            connection.tap do |thread|
              thread.report_on_exception = false
              # Keep only live connections. A new Array: #await_answers and
              # #stop may be walking the old one.
              @connection_threads = @connection_threads.select(&:alive?) << thread
            end
            failures.ok!
          rescue IOError, Errno::EBADF => e
            Log.exception(:bridge, "accept_loop_failed", e) if e.is_a?(Errno::EBADF) && !stopped?
            break
          rescue StandardError => e
            failures.failed!(e) { |error| Log.exception(:bridge, "accept_loop_failed", error) } unless stopped?
            rs, = IO.select([@wake_reader], nil, nil, ACCEPT_BACKOFF_SECONDS)
            break if rs&.include?(@wake_reader)
          end
        end
      rescue StandardError => e
        # No accept loop, no bridge: every client of this worker loses it.
        # (#stop closing the server ends the loop the same way: not a failure.)
        Log.exception(:bridge, "accept_loop_failed", e) unless stopped?
      end
    end
  end
end
