# frozen_string_literal: true

require "json"
require_relative "../degrade"
require_relative "../redact"
require_relative "../llm/utf8_scrub"

module Samagotchi
  class Bridge
    # The core gate every audience's output goes through before its log
    # (Bridge::Audience; docs/internals/audiences.md): whatever the
    # projector made of the owner's events, and every turn's settled items
    # (#items: the fold, the snapshot's and the turn sink's only source,
    # never holds ungated data).
    #
    # An event passes only when its type is one the registration lists
    # (+outputs+: default drop; reset and snapshot never, they are the
    # writer's frames); it loses the owner's event_seq and event_id (the
    # audience log numbers its own), its top-level keys become symbols, every
    # string in it goes through Redact with the owner's +secrets+, and it
    # must fit MAX_EVENT_BYTES as JSON (else it is dropped, logged).
    class AudienceGate
      MAX_EVENT_BYTES = 256 * 1024
      MAX_TURN_BYTES = 4 * 1024 * 1024
      # The writer's frames: never an event in an audience's log (a ringed
      # reset would replay as an ordinary frame).
      NEVER = %w[reset snapshot].freeze
      OWNER_KEYS = %i[event_seq event_id].freeze

      # Too big to send: dropped, one degrade line.
      class TooLarge < StandardError; end

      # @param outputs [Set<String>] the event types it lets through
      # @param secrets [#call] -> [String] literals never shown (the owner's)
      # @param audience [String] its name, for the log
      # @param cwd [String, nil] the session's folder: paths in it shown
      #   relative (Redact.within), as the audience's own Redact shows them
      def initialize(outputs:, secrets:, audience:, cwd: nil)
        @outputs = outputs
        @secrets = secrets
        @audience = audience
        @cwd = cwd
      end

      # @param event [Hash] a projector's output event
      # @return [Hash, nil] the event the log takes, nil when dropped
      def event(event)
        return nil unless event.is_a?(Hash)

        shaped = event.to_h { |key, value| [key.to_sym, value] }
        type = shaped[:type].to_s
        return nil if NEVER.include?(type) || !@outputs.include?(type)

        gated = Redact.deep(shaped.except(*OWNER_KEYS), viewer)
        fits?(gated, MAX_EVENT_BYTES, "audience_event_too_large", type: type) ? gated : nil
      end

      # @param items [Array] one turn's items (a projector's #turn_items)
      # @return [Array, nil] the items the fold takes, nil when they don't fit
      def items(items)
        return nil unless items.is_a?(Array)

        gated = Redact.deep(items, viewer)
        fits?(gated, MAX_TURN_BYTES, "audience_turn_too_large") ? gated : nil
      end

      # @param value [Hash] a registration's seed
      # @return [Hash, nil] the seed the fold takes, nil when it isn't a Hash
      #   or doesn't fit MAX_EVENT_BYTES
      def value(value)
        return nil unless value.is_a?(Hash)

        gated = Redact.deep(value, viewer)
        fits?(gated, MAX_EVENT_BYTES, "audience_seed_too_large") ? gated : nil
      end

      # @param value [Hash] a finished turn's drawing (a projector's
      #   #turn_drawing)
      # @return [Hash, nil] the drawing the fold takes, nil when it isn't a
      #   Hash or doesn't fit MAX_TURN_BYTES (a turn's, as its items)
      def drawing(value)
        return nil unless value.is_a?(Hash)

        gated = Redact.deep(value, viewer)
        fits?(gated, MAX_TURN_BYTES, "audience_drawing_too_large") ? gated : nil
      end

      private

      # The owner's secrets as of now (the token may have rotated), and the
      # session's folder.
      def viewer
        Redact::Viewer.new(cwd: @cwd, secrets: Array(@secrets.call))
      end

      def fits?(value, max, event, **fields)
        size = json(value).bytesize
        return true if size <= max

        Degrade.note(:bridge, event, TooLarge.new("#{size} bytes over #{max}"), audience: @audience, **fields)
        false
      end

      def json(value)
        JSON.generate(value)
      rescue JSON::GeneratorError
        JSON.generate(LLM::Utf8Scrub.call(value))
      end
    end
  end
end
