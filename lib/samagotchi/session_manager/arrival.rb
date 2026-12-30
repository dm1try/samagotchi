# frozen_string_literal: true

module Samagotchi
  class SessionManager
    # Whether a message that got no 202 may have arrived all the same, and
    # the one place that has the words for it: #deliver_turn's
    # DeliverResult#detail, the attached TUI's line, a remote's lost reply.
    # "Not sent" is said only where that is sure: the Bridge answered that it
    # didn't take the message, or nothing was posted.
    module Arrival
      # The ack's (and chi web's 504 body's) +arrival+ when it isn't known.
      UNKNOWN = "unknown"
      # Read past its deadline and dropped by the Bridge, which looks the id
      # up first: no earlier try of it is in either.
      NOT_SENT = "the session's worker did not answer, so the message was not sent"
      # Nothing was posted (or the connection was refused): true of this try
      # only, an earlier one with the same id may be in.
      NOT_THIS_TIME = "so the message was not sent this time"
      TOO_LARGE = "the message is too large for the session's worker, so it was not sent"
      NOT_SAVED = "the session's worker could not save the message, so it was not sent; send it again"
      # How an agent with the list_sessions tool checks (Tools::ListSessions).
      LIST_SESSIONS = "list_sessions shows whether it runs, the messages that wait there and its last prompt"
      # The errors of a 5xx whose sender knows the message didn't go in: the
      # Bridge's failed write, chi web's own answers.
      NOT_TAKEN = %w[enqueue_failed worker_timeout server_stopping].freeze

      module_function

      # @param who [String] who left the message unconfirmed
      # @param same_id [Boolean] the sender gave the message its own id and
      #   sends it again with that one (KnownInput): only then is it safe
      # @return [String]
      def unknown_words(who: "the session's worker", same_id: false)
        again = same_id ? "sent again unchanged, it won't run twice" : "check the session before you send it again"
        "#{who} did not confirm the message, so it isn't known whether it arrived; #{again}"
      end

      # @param detail [String] #unknown_words, or a server's own
      # @return [Hash] the ack of a DeliverResult, the body of a 504
      def unknown_ack(detail = unknown_words)
        { "error" => "worker_timeout", "detail" => detail, "arrival" => UNKNOWN }
      end

      # Whether the message may be in though +reply+ is no 202: a connection
      # closed before the whole reply (status 0, or a body cut short), an
      # answer that isn't chi's (a proxy's), a handler that raised, or a chi
      # web that says so. A 4xx is a refusal: nothing went in.
      # @param reply [BridgeClient::Response, HTTPTransport::Reply]
      def unknown?(reply)
        return false if (400..499).cover?(reply.status)

        json = reply.json
        return true unless json.is_a?(Hash)

        json["arrival"] == UNKNOWN || !NOT_TAKEN.include?(json["error"])
      end
    end
  end
end
