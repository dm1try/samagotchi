# frozen_string_literal: true

require "json"
require_relative "../bridge/bounded_queue"
require_relative "proxy_stream_body"

module Samagotchi
  module Web
    class App
      # GET /api/events: the loop's longest wait before it looks at whether
      # the hub or the server is shutting down.
      EVENTS_POLL = 1.0

      # One tab's GET /api/events: a bounded queue behind a lambda sink,
      # subscribed and snapshotted as one step under the hub's lock, then
      # drained onto the socket. The loop ends when the hub stops or the
      # server leaves :Running (rackup's WEBrick joins every request thread
      # before returning, so a loop that waited on the queue alone would
      # hang Ctrl-C while a tab is open), when the tab's socket closed (the
      # hijack's peer) and when the queue overflowed: the reconnect's
      # snapshot is the recovery.
      class EventsBody
        # Subscribes now: the snapshot is the list as of the request, and
        # what changes between here and the socket queues up behind it.
        def initialize(hub:, project_root:, heartbeat:, capacity:, server_running:)
          @hub = hub
          @project_root = project_root
          @heartbeat = heartbeat
          @server_running = server_running
          @queue = Bridge::BoundedQueue.new(capacity: capacity)
          @handle, @snapshot = @hub.subscribe(->(event) { @queue.push(event) }, snapshot: true, project_root: project_root)
          # Read after subscribing: a change in between is also a queued event.
          @chi_state = @hub.chi_state
        end

        # @param peer [IO, nil] the tab's socket (the hijack's): the loop also
        #   ends once it closed (ProxyStreamBody.peer_open?, asked at each
        #   EVENTS_POLL wait), so a closed tab frees this thread and its hub
        #   subscriber then, not at the next ping; nil (the enumerable
        #   transport) leaves that to the handler's write
        def each(peer: nil)
          # The page compares this full chi state with the one it was served by.
          snapshot = { sessions: @snapshot }.merge(@chi_state)
          update_state = @hub.update_state
          snapshot[:chi_update] = update_state if update_state
          yield frame(nil, "snapshot", snapshot)
          last_write = monotonic
          loop do
            event = @queue.pop([@heartbeat, EVENTS_POLL].min)
            if event
              break if @queue.overflow_dropped?

              next unless in_scope?(event)

              yield frame(event.seq, event.type, event.data)
              last_write = monotonic
            else
              # What was queued before the stop still goes out.
              break if @hub.stopped? || !@server_running.call
              break if peer && !ProxyStreamBody.peer_open?(peer)

              if monotonic - last_write >= @heartbeat
                yield ": ping\r\n\r\n"
                last_write = monotonic
              end
            end
          end
        ensure
          close
        end

        # Rack calls it when the body is done with, served or not.
        def close
          @handle.unsubscribe
        end

        private

        # A session outside ?dir's project is not this tab's (its removal
        # still goes out: harmless).
        def in_scope?(event)
          return true if @project_root.nil? || event.type != "session"

          event.data[:session][:project_root] == @project_root
        end

        def frame(id, type, data)
          lines = []
          lines << "id: #{id}" if id
          lines << "event: #{type}"
          JSON.generate(data).each_line { |line| lines << "data: #{line.chomp}" }
          lines.join("\r\n") + "\r\n\r\n"
        end

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
