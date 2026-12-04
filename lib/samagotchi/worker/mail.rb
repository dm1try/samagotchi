# frozen_string_literal: true

require_relative "../log"
require_relative "../peer_receipts"
require_relative "../peer_wait_expiry"

module Samagotchi
  class Worker
    # A peer's mail on the worker's side: the absorb and the mail wake turn
    # it may start (WorkerInbound#absorb_mail), the hold a pass gives, and
    # the receipts' end of every turn (PeerReceipts#turn_ended), and the
    # peer wake count's save (#save_peer_wakes), and a /<peer> pair wait
    # that ran out (#expire_peer_waits, from #idle_pass). Reads
    # @inbound, @exit_claim and @peer_receipts, and @unmarked_this_turn
    # (#run_wake sets it). See docs/internals/peers.md.
    module MailPart
      private

      # This session's /<peer> pair waits past their 10 minutes, between
      # turns (PeerWaitExpiry): removed, and the peer's bundle says so once
      # (Engine#peer_wait_ended). A failure is logged; the loop goes on.
      def expire_peer_waits
        @peer_waits ||= PeerWaitExpiry.new(session_id: @session_id, state_dir: @state_dir, registry: @engine.peer_registry,
                                           on_ended: ->(peer) { @engine.peer_wait_ended(peer) })
        @peer_waits.call
      rescue StandardError => e
        Log.exception(:peer, "peer_wait_expiry_failed", e, sid: @session_id)
      end

      # A peer's mail (WorkerInbound#absorb_mail), and the mail wake turn it
      # may start. A failure to read or write it (or in that turn) is logged:
      # the next pass tries again.
      # @param hold [Symbol, nil] why a wake can't run now (MailPart::CALLER_HOLDS)
      # @return [Boolean] whether a wake turn ran
      def absorb_mail(hold: nil)
        mail_wake = @inbound.absorb_mail(hold: hold)
        return false unless mail_wake

        run_mail_wake_turn(mail_wake)
        true
      rescue SystemCallError, IOError => e
        Log.exception(:worker, "mail_failed", e)
        false
      end

      # Why a pass's mail can't wake chi: an exit a client asked for, or
      # input queued (its turn reads the mail); nil when it may.
      def pass_hold
        return :exit if @exit_claim.taken?

        :queued unless nothing_queued?
      end

      # A turn +id+ starts: the peer notes waiting are read by it
      # (PeerReceipts#turn_started); whether a wake's note goes back plain
      # (#run_wake sets it) starts false.
      # Logged, never raised: the turn runs without it.
      def peer_turn_started(id)
        @unmarked_this_turn = false
        @peer_receipts.turn_started(id)
      rescue SystemCallError, IOError => e
        Log.exception(:worker, "peer_receipts_failed", e)
      end

      # PeerReceipts' on_change: a receipt changed (held, noted, read,
      # ended…), written after the notes' :context_added, so an open page
      # reads GET …/peers again (its chip's list). An older page reads
      # GET …/context instead; none before the Engine's event log.
      def peer_receipts_changed
        @event_log&.announce(type: :chips_updated, session_id: @session_id, at: Time.now.utc.iso8601(3), peers: true)
      end

      # WorkerWakes' on_peer_count: the peer wake turns in a row, saved so
      # the next worker starts from them (PeerReceipts#peer_wakes=). Logged,
      # never raised: a lost save is a reset of the count.
      def save_peer_wakes(count)
        @peer_receipts.peer_wakes = count
      rescue SystemCallError, IOError => e
        Log.exception(:worker, "peer_wakes_not_saved", e)
      end

      def settle_peer_turn(id, result, error)
        yielded = false
        yield
        yielded = true
      ensure
        peer_receipts_ended(id, result, error || (yielded ? nil : $!))
      end

      # The receipts the turn +id+ woke or read (PeerReceipts#turn_ended): how
      # it ended, or held when a wake's note went back plain. Logged, never
      # raised: the turn's own save comes next.
      def peer_receipts_ended(id, result, error)
        outcome = if error then :failed
                  elsif result&.canceled? then :canceled
                  else :completed
                  end
        @peer_receipts.turn_ended(id, outcome: outcome, unmarked: @unmarked_this_turn)
      rescue SystemCallError, IOError => e
        Log.exception(:worker, "peer_receipts_failed", e)
      end
    end
  end
end
