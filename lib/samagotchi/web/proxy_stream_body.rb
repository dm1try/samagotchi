# frozen_string_literal: true

module Samagotchi
  module Web
    class App
      # Proxy body that streams from the per-session Bridge TCP server, its
      # bytes unchanged (the owner's stream, or a participant's audience:
      # the worker's own projected copy). It ends when the Bridge closes the
      # stream or, as EventsBody, when +server_running+ says no: the server
      # left :Running (rackup's WEBrick joins every request thread before
      # returning, and a read blocked on a quiet worker would hang Ctrl-C of
      # chi web), or a participant's grant ended (App#stream_running).
      class ProxyStreamBody
        # @param headers [Hash] the request's Rack env; only its Last-Event-ID
        #   is kept (the env carries the token cookie, never held or inspected)
        # @param client [BridgeClient] the session's Bridge (App#link_client)
        # @param opened [BridgeClient::StreamOpen::Opened] the socket whose
        #   200 was answered to the caller
        def initialize(client:, opened:, query:, headers:, server_running: -> { true })
          @client = client
          @opened = opened
          @query = query
          @last_event_id = headers["HTTP_LAST_EVENT_ID"]
          @server_running = server_running
        end

        # Reads at most this many times per check: a client still sending
        # is alive (its bytes are dropped).
        PEER_READS = 4

        # Whether the client at the other end of +io+ is still there: false
        # once it closed (EOF) or reset. Asked at each of read_stream's
        # STREAM_POLL waits, so a closed tab ends the stream (and frees the
        # worker's) within 0.5 s instead of at the next heartbeat write.
        # Bytes the client sends are read and dropped: the response is
        # `Connection: close` (no body size), so they can't be a next request.
        # Only a socket is checked (as SSEWriter#watch_hangup): a spec's
        # StringIO or write-only sink, or a pipe, counts as open.
        # @param io [Object] the hijacked client socket
        # @return [Boolean]
        def self.peer_open?(io)
          return true unless io.is_a?(BasicSocket)

          PEER_READS.times do
            read = io.read_nonblock(4096, exception: false)
            return false if read.nil?
            return true if %i[wait_readable wait_writable].include?(read)
          end
          true
        rescue IOError, SystemCallError
          false
        end

        # @param peer [IO, nil] the client's socket (the hijack's): the stream
        #   also ends once it closed (.peer_open?); nil (the enumerable
        #   transport) leaves that to the handler's write
        def each(peer: nil, &)
          opened = @opened
          return unless opened

          running = peer ? -> { @server_running.call && self.class.peer_open?(peer) } : @server_running
          @client.read_stream(opened, running: running) { |chunk| yield(chunk) unless chunk.empty? }
        ensure
          @opened = nil
        end

        def close
          opened = @opened
          @opened = nil
          opened&.sock&.close
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
