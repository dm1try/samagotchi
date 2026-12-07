# frozen_string_literal: true

require_relative "../redact"
require_relative "audience_never_list"
require_relative "audience_text_guard"

module Samagotchi
  class Bridge
    # One audience instance's stages, in order (docs/internals/audiences.md,
    # The core stages): the registration's projector, then core's text guard
    # (AudienceTextGuard), never-list (AudienceNeverList) and gate
    # (AudienceGate). Whatever projector is
    # registered, its output passes core's stages: it decides how the
    # audience's copy looks, core decides that nothing secret passes. Pure:
    # no Bridge, no thread, no lock; one per generation (built where its
    # projector is, so a poison's new generation starts a new guard). A raise
    # in any stage is the caller's (Bridge::Audience: a poison, or a degrade
    # for a turn's items, drawing and the seed).
    class AudiencePipeline
      attr_reader :projector

      # The stages for +registration+'s +viewer+ (the factories called now:
      # constructors only).
      # @param gate [AudienceGate]
      def self.for(registration, viewer, gate:)
        secrets = registration.secrets
        cwd = registration.cwd
        new(projector: registration.projector.call(viewer),
            guard: AudienceTextGuard.new(viewer: -> { Redact::Viewer.new(cwd: cwd, secrets: Array(secrets.call)) }),
            never: AudienceNeverList.new(audience: registration.name), gate: gate)
      end

      # @param never [AudienceNeverList, nil] nil: none (a spec of what
      #   comes before it)
      # @param gate [AudienceGate, nil] nil: none (a spec of what comes
      #   before it)
      def initialize(projector:, guard:, never: nil, gate: nil)
        @projector = projector
        @guard = guard
        @never = never
        @gate = gate
      end

      # @param owner [Hash] the owner's event (ClientEvent's shape, string
      #   keys from a JSON round trip)
      # @return [Array<Hash>] the events the audience's log takes
      def event(owner)
        outputs = @guard.event(owner, Array(@projector.event(owner))).map { |out| never(out) }
        @gate ? outputs.filter_map { |out| @gate.event(out) } : outputs
      end

      # One finished turn's items from its messages.
      # @return [Array, nil] the fold's items ([] for none), nil when they
      #   don't fit
      def turn_items(messages)
        items = @projector.turn_items(messages)
        return items unless items.is_a?(Array) && !items.empty?

        guarded = never(@guard.items(items))
        @gate ? @gate.items(guarded) : guarded
      end

      # Whether its projector draws a finished turn (#turn_drawing).
      def drawing? = @projector.respond_to?(:turn_drawing)

      # A finished turn's drawing (the full +messages+, its TurnRanges
      # +range+, its gated +items+).
      # @return [Hash, nil]
      def turn_drawing(messages, range, items)
        guarded = never(@guard.drawing(@projector.turn_drawing(messages, range, items)))
        @gate ? @gate.drawing(guarded) : guarded
      end

      # The registration's seed value (what the session was doing as the
      # instance attached).
      # @return [Hash, nil]
      def seed(value)
        value = never(value)
        @gate ? @gate.value(value) : value
      end

      private

      def never(value) = @never ? @never.strip(value) : value
    end
  end
end
