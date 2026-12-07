# frozen_string_literal: true

require_relative "../degrade"
require_relative "../events"

module Samagotchi
  class Bridge
    # One audience instance's subscriber of the owner's event log
    # (Bridge::Audience; docs/internals/audiences.md). #call runs on the
    # turn's thread under the event log's lock, so it only checks the type
    # against the audience's interest and pushes: no projection, no I/O.
    #
    # Its queue is bounded; on overflow the oldest item goes and the gap
    # flag is set and stays set (unlike BoundedQueue's, which clears itself
    # when the queue refills from empty) until the instance starts a new
    # generation (#reset!, under the event log's lock).
    #
    # At a turn's end (and at an :answer_display, which may follow it when
    # the end said display_pending) the item also carries the session's
    # messages: the array itself, not a copy (O(1); the Engine replaces the
    # session's messages, never changes them in place: Bridge::ENGINE_CALLS
    # :session), the turn's own range in it named by the end event.
    class AudienceFeed
      # An owner event, with the session's messages when it ends a turn.
      Item = Data.define(:event, :messages)

      DEFAULT_CAPACITY = 1024
      # The events whose item carries the messages.
      CAPTURE = (Events::TURN_END + %i[answer_display]).freeze

      # @param interest [Set<String>, :all] the owner event types it takes
      # @param messages [#call] -> the session's messages now (Engine#session)
      def initialize(interest:, messages:, capacity: DEFAULT_CAPACITY)
        @interest = interest
        @messages = messages
        @capacity = [1, capacity].max
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @items = []
        @gap = false
        @accepted = 0
        @dropped = 0
      end

      # The owner log's observer: on the turn's thread, never blocks.
      def call(event)
        type = event[:type]
        return unless interested?(type)

        push(Item.new(event: event, messages: CAPTURE.include?(type) ? @messages.call : nil))
      rescue StandardError => e
        # A bad event must not break the running turn; what it lost is a
        # gap (the instance starts over).
        @mutex.synchronize { @gap = true }
        Degrade.note(:bridge, "audience_feed_failed", e)
      end

      # @return [Boolean] whether the audience takes +type+
      def interested?(type)
        return true if @interest == :all

        @interest.include?(type.is_a?(Symbol) ? type.name : type.to_s)
      end

      # The oldest item, waiting up to +timeout+ seconds (never forever);
      # nil when none came or on #wake!.
      # @return [Item, nil]
      def pop(timeout)
        @mutex.synchronize do
          @cv.wait(@mutex, timeout) if @items.empty?
          @items.shift
        end
      end

      # @return [Boolean] whether no item waits
      def empty?
        @mutex.synchronize { @items.empty? }
      end

      # @return [Integer] how many items wait
      def size
        @mutex.synchronize { @items.size }
      end

      # Wakes a #pop now (the instance is closing).
      def wake!
        @mutex.synchronize { @cv.broadcast }
      end

      # @return [Boolean] whether an item was dropped since the last #reset!
      def gap?
        @mutex.synchronize { @gap }
      end

      # A new generation starts from here: the queue and the gap go. Called
      # with the owner's event log held, so no event falls between.
      def reset!
        @mutex.synchronize do
          @items.clear
          @gap = false
        end
      end

      # @return [Hash] {accepted:, dropped:} since it was made
      def counts
        @mutex.synchronize { { accepted: @accepted, dropped: @dropped } }
      end

      private

      def push(item)
        @mutex.synchronize do
          @items << item
          @accepted += 1
          if @items.size > @capacity
            @items.shift
            @dropped += 1
            @gap = true
          end
          @cv.signal
        end
      end
    end
  end
end
