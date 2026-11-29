# frozen_string_literal: true

require_relative "peer_mailbox"
require_relative "peer_presence"

module Samagotchi
  # The worker's check for a wait that ran out (/claude pair's mark,
  # PeerPresence; owner decision 7): at the worker's start and on each idle
  # pass (between turns, Worker#idle_pass), this session's marks past their
  # 10 minutes are removed and, once per mark, +on_ended+ gets the peer: the
  # Engine fires :peer_wait_ended, and the peer's bundle says "No Claude
  # Code session came in 10 min; /claude pair to wait again." (ctx.notify:
  # a :hook_notice kept in cards.json; never a message, no turn). A restart
  # within or after the 10 minutes is the same check. Only this worker
  # removes a timed-out mark (its unpair and its delete too): every other
  # reader treats it as absent, so the line isn't lost. A mark of a session
  # paired meanwhile, or of a peer no loaded bundle declares, goes without
  # a word.
  class PeerWaitExpiry
    # The folder is read at most this often (the pass runs on every wake).
    EVERY_SECONDS = 5

    # @param registry [PeerRegistry] the peers the loaded bundles declared
    # @param on_ended [#call] gets the peer's name
    def initialize(session_id:, state_dir:, registry:, on_ended:)
      @session_id = session_id
      @state_dir = state_dir
      @registry = registry
      @on_ended = on_ended
      @looked_at = nil
    end

    def call(now: Time.now)
      return if @looked_at && now - @looked_at < EVERY_SECONDS

      @looked_at = now
      PeerPresence.session_marks(@session_id, state_dir: @state_dir).each do |peer, mark|
        next unless mark.stale?(now)
        next unless PeerPresence.stop_waiting(peer, @session_id, state_dir: @state_dir)
        next if PeerMailbox.link(@session_id, peer, state_dir: @state_dir)
        next unless @registry&.declared?(peer)

        @on_ended.call(peer)
      end
    end
  end
end
