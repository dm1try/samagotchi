# frozen_string_literal: true

require "openssl"
require_relative "../bridge_secret"
require_relative "../log"
require_relative "../proxy_trace"

module Samagotchi
  class Bridge
    # Refuse browser and proxied requests and check the Bridge's secret.
    # Mixed into Bridge; used by #handle_connection.
    module RequestGate
      private

      LOOPBACK_NAMES = %w[127.0.0.1 [::1] localhost].freeze
      REFUSED_LOG_INTERVAL = 60.0

      # Only chi's Ruby clients talk to the Bridge, and they send no Origin and
      # no Sec-Fetch-Site. A browser page always sends one of them (another
      # website's text/plain POST needs no preflight), and a DNS-rebound page
      # also has a foreign Host. Headers are the raw ones, lowercased.
      # A request through a proxy (an auth proxy forwarding every port, as a
      # work pod's does) carries a trace chi's own clients never send
      # (ProxyTrace: X-Forwarded-*, Forwarded, X-Real-IP, X-Auth-Request-*…,
      # underscore twins too): refused, whoever signed in to the proxy. chi
      # web's stream proxy forwards Last-Event-ID only (ProxyStreamBody).
      def proxied_request?(headers) = headers.keys.any? { |name| ProxyTrace.header?(name) }

      # Whether the request names this Bridge's secret (SECRET_HEADER), compared
      # in constant time. Every route asks for it, the stream and the read-only
      # ones too: what they show is the session itself.
      def secret_ok?(headers)
        given = headers[BridgeSecret::HEADER.downcase]
        given.is_a?(String) && OpenSSL.secure_compare(given, @secret)
      end

      # A refusal's log line, at most once a minute per +kind+: a scan through
      # a forward, or an old chi web's every poll, would fill the log. The path
      # only, never a header.
      def note_refused(kind, event, path)
        now = monotonic_now
        due = @refused_log_mutex.synchronize do
          last = @refused_logged_at[kind]
          (last.nil? || now - last >= REFUSED_LOG_INTERVAL).tap { |fresh| @refused_logged_at[kind] = now if fresh }
        end
        Log.warn(:bridge, event, path: path) if due
      end

      def browser_request?(headers)
        return true if headers.key?("origin")
        return true if headers.key?("sec-fetch-site") && headers["sec-fetch-site"].downcase != "none"

        host = headers["host"].to_s
        !host.empty? && !LOOPBACK_NAMES.include?(host.downcase.sub(/:\d*\z/, ""))
      end
    end
  end
end
