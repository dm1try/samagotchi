# frozen_string_literal: true

require "time"
require_relative "analytics_file"
require_relative "degrade"
require_relative "peer_exchanges"
require_relative "peer_mailbox"

module Samagotchi
  # The peer mail's cold hold (WorkerInbound::MailPart#mail_hold, reason
  # :cold): a message a peer starts on its own (no +re+ naming a send of
  # chi's), or an agreeing closer (VERDICT OK), doesn't wake chi while its
  # prompt cache is cold: a turn then re-reads the whole conversation at
  # the write price. It waits as a note for the user's next message. An
  # answer chi asked for still wakes it (docs/peers.md, Held reasons).
  #
  # "Cold": the host keeps a TTL'd cache for the session (its requests carry
  # breakpoints: Engine#remote_cache_ttl; a local model has none), the last
  # turn ended longer ago than that TTL (Session#last_turn's ended_at: saved,
  # so a new worker reads it; a ContinueOffer stamp or a failed turn's taken
  # as it is, which is never earlier than the last request), and the
  # conversation is above FLOOR_TOKENS (analytics.json's context.used_tokens),
  # so a small session is never held. Anything unknown is warm: no ended_at
  # (a new link), no count, an unparsable time.
  module PeerCold
    # A conversation this small is never held: its re-read is cheap.
    FLOOR_TOKENS = 20_000

    module_function

    # @param ttl [Integer, nil] seconds the host keeps the cache; nil: no breakpoints
    # @param last_turn [LastTurn, nil] the session's last turn
    # @param used_tokens [Integer, nil] the conversation's size
    # @param now [Time]
    def cold?(ttl:, last_turn:, used_tokens:, now:)
      return false unless ttl.is_a?(Integer) && ttl.positive?
      return false unless used_tokens.is_a?(Integer) && used_tokens > FLOOR_TOKENS

      ended = ended_at(last_turn)
      !ended.nil? && now - ended > ttl
    end

    # The conversation's size the last turn saved (analytics.json), nil
    # when there is none.
    # @return [Integer, nil]
    def used_tokens(session_dir)
      value = AnalyticsFile.read(session_dir)&.dig("context", "used_tokens")
      value.is_a?(Integer) ? value : nil
    end

    # Whether +message+ (a PeerMessage of +peer+'s in +session_id+) is an
    # answer chi asked for: its +re+ names a "sent" row of PeerExchanges in
    # this session or in the one it continues (an answer forwarded after a
    # continue names the previous link's send) that no earlier message of
    # the peer's claimed (PeerExchanges.joined: one answer claims a send),
    # so an old or repeated +re+ doesn't wake chi cold. A log that is there
    # and can't be read counts as asked: never hold an answer on a doubt.
    def asked_for?(message, peer, session_id:, continues:, state_dir:)
      re = message.re
      return false if re.nil? || re.to_s.empty?

      Degrade.call(:peer, "peer_exchanges_unreadable", fallback: true) do
        ids = [continues, session_id].compact
        sends = ids.flat_map { |id| PeerExchanges.read!(id, state_dir: state_dir) }
                   .select { |entry| entry["peer"].to_s == peer.to_s && %w[sent send_failed].include?(entry["t"]) }
        next false unless sends.any? { |entry| entry["t"] == "sent" && entry["id"] == re }

        answers = ids.flat_map { |id| earlier_answers(id, peer, message, own: id == session_id, state_dir: state_dir) }
        mine = { "t" => "answer", "peer" => peer.to_s, "re" => re, "serial" => message.serial, "at" => message.at }
        PeerExchanges.joined(sends + answers + [mine], last: sends.size + answers.size + 1)
                     .any? { |row| row[:id] == re && row.dig(:answer, :serial) == message.serial && row.dig(:answer, :at) == message.at }
      end
    end

    # The peer's messages in +id+ before +message+ (in its own session, the
    # lower serials; in the previous link, all), as PeerExchanges answer rows.
    def earlier_answers(id, peer, message, own:, state_dir:)
      PeerMailbox.messages(id, peer.to_s, since: 0, state_dir: state_dir).filter_map do |entry|
        next unless entry.is_a?(PeerMailbox::PeerMessage) && (!own || entry.serial < message.serial)

        { "t" => "answer", "peer" => peer.to_s, "re" => entry.re, "serial" => entry.serial, "at" => entry.at }
      end
    end

    def ended_at(last_turn)
      stamp = last_turn&.ended_at
      stamp ? Time.iso8601(stamp.to_s) : nil
    rescue ArgumentError
      nil
    end
  end
end
