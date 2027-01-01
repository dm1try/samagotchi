# frozen_string_literal: true

require "socket"

module Samagotchi
  module Web
    # Whether the client of a request is still there, looked at just before
    # its answer goes out: a wait runs for up to half a minute, and WEBrick
    # doesn't say when the client hung up meanwhile. Used where chi acts on
    # an answer having arrived (AskRoutes#spoken).
    module ClientSocket
      ENV_KEY = "samagotchi.client_socket"

      # The request's socket in the Rack env. Prepended to
      # WEBrick::HTTPRequest by Server.
      module InEnv
        def meta_vars = super.merge(ENV_KEY => @socket)
      end

      module_function

      # Whether the socket is open with nothing more to read: a closed one
      # reads as its end. false when it can't be told (no socket in the env,
      # an error, bytes that hide what comes after them).
      #
      # It sees the connection's other end, which behind a proxy is the
      # proxy: a client that left is seen when the proxy closes its side then
      # (docs/thin-clients.md, The next message answers the question).
      def open?(env)
        io = env[ENV_KEY]&.to_io or return false

        io.recv_nonblock(1, Socket::MSG_PEEK, exception: false) == :wait_readable
      rescue IOError, SystemCallError
        false
      end
    end
  end
end
