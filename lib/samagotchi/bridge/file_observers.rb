# frozen_string_literal: true

require_relative "pending_card"

module Samagotchi
  class Bridge
    # The persistent observers that keep a file in the session's folder for
    # `chi web`'s session hub, which watches files, not workers: the running
    # turn's open card (PendingCard). Each is cleared as the Bridge starts
    # (a worker that died left it) and as it stops, and subscribed in
    # between. Each rescues its own errors: never breaks the running turn.
    class FileObservers
      # @param session_dir [String] the session's folder
      def initialize(session_dir)
        @observers = [PendingCard.new(session_dir)]
        @handles = []
      end

      # Clear what a worker before left, then follow +event_log+.
      def start(event_log)
        @observers.each(&:clear)
        @handles = @observers.map { |observer| event_log.subscribe(observer: observer) }
        self
      end

      # Stop following and clear. Safe to call again, and before #start.
      def stop
        @handles.each(&:unsubscribe)
        @handles = []
        @observers.each(&:clear)
        nil
      end
    end
  end
end
