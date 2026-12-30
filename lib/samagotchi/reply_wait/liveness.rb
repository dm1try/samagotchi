# frozen_string_literal: true

require "time"
require_relative "../session"
require_relative "../starting_marker"
require_relative "../worker_link"

module Samagotchi
  module ReplyWait
    # Who runs the session, as one look of a wait reads it: one owner lock
    # read and one WorkerLink resolve on it. Two readers on purpose:
    # #owner? (any kind, a one-turn chi run's too: its turn is alive) for
    # whether the worker is gone, #worker_owned? (a worker's lock) for
    # whether a question waits for an answer (a one-turn run's is answered
    # there; a dead worker's waits for no one). With no owner, #starting?
    # tells a worker on its way from a gone one.
    class Liveness
      def initialize(id, state_dir:)
        @id = id
        @state_dir = state_dir
      end

      # The lock's holder (OwnerLock.for_session).
      # @return [OwnerLock::Owner, nil]
      def owner
        return @owner if defined?(@owner)

        @owner = OwnerLock.for_session(@id, state_dir: @state_dir)
      end

      def owner? = !owner.nil?

      # A worker is being started and doesn't hold the lock yet. Reads the
      # marker's file, so ask only with no owner.
      def starting? = StartingMarker.fresh?(@id, state_dir: @state_dir)

      # A worker is being started, or took the lock after +saved_at+, a
      # session's updated_at: what that save says is an earlier worker's.
      # The marker first: a worker takes the lock before it clears it.
      # @param saved_at [String] ISO 8601
      def starting_after?(saved_at)
        return true if starting?
        return false unless owner&.worker?

        Time.iso8601(saved_at.to_s) < Time.iso8601(owner.started_at.to_s)
      rescue ArgumentError
        false
      end

      def worker_owned?
        return @worker_owned if defined?(@worker_owned)

        @worker_owned = WorkerLink.resolve(Session.session_dir(@id, state_dir: @state_dir), unlink: false,
                                                           owner: owner).worker_owned?
      end
    end
  end
end
