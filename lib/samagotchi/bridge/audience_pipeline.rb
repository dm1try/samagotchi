# frozen_string_literal: true

require_relative "../redact"
require_relative "audience_never_list"
require_relative "audience_text_guard"

module Samagotchi
  class Bridge
    # One audience instance's stages, in order (docs/internals/audiences.md,
    # The core stages): core's input filter (the registration's +filter+:
    # what the projector is given of the owner's events, a turn's messages,
    # its drawing and the turn state; none: those as they are), the
    # registration's projector, then core's text guard (AudienceTextGuard),
    # never-list (AudienceNeverList) and gate (AudienceGate). Whatever
    # projector is registered, it gets only what the filter passed and its
    # output passes core's stages: it decides how the audience's copy looks,
    # core decides that nothing secret or owner-only passes. Pure:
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
        seed = registration.seed
        new(filter: registration.filter&.call(viewer), projector: registration.projector.call(viewer),
            guard: AudienceTextGuard.new(viewer: -> { Redact::Viewer.new(cwd: cwd, secrets: Array(secrets.call)) }),
            never: AudienceNeverList.new(audience: registration.name), gate: gate,
            seed: seed && ->(owner) { seed.call(viewer, owner) })
      end

      # @param filter [Object, nil] core's input filter (nil: none)
      # @param never [AudienceNeverList, nil] nil: none (a spec of what
      #   comes before it)
      # @param gate [AudienceGate, nil] nil: none (a spec of what comes
      #   before it)
      # @param seed [#call, nil] (owner) -> the registration's seed value
      def initialize(projector:, guard:, filter: nil, never: nil, gate: nil, seed: nil)
        @filter = filter
        @projector = projector
        @guard = guard
        @never = never
        @gate = gate
        @seed = seed
      end

      # @param owner [Hash] the owner's event (ClientEvent's shape, string
      #   keys from a JSON round trip)
      # @return [Array<Hash>] the events the audience's log takes
      def event(owner)
        input = @filter ? @filter.event(owner) : owner
        # The guard sees every owner event, the ones the filter drops too:
        # its boundaries are the owner's.
        outputs = @guard.event(owner, input.nil? ? [] : Array(@projector.event(input))).map { |out| never(out) }
        @gate ? outputs.filter_map { |out| @gate.event(out) } : outputs
      end

      # One finished turn's items from its messages.
      # @return [Array, nil] the fold's items ([] for none), nil when they
      #   don't fit
      def turn_items(messages)
        items = @projector.turn_items(@filter ? @filter.turn_items(messages) : messages)
        return items unless items.is_a?(Array) && !items.empty?

        guarded = never(@guard.items(items))
        @gate ? @gate.items(guarded) : guarded
      end

      # Whether its projector draws a finished turn (#turn_drawing).
      def drawing? = @projector.respond_to?(:turn_drawing)

      # A finished turn's drawing (the full +messages+, its TurnRanges
      # +range+, its gated +items+; with a filter, the projector gets what
      # it made of them in place of +messages+).
      # @return [Hash, nil]
      def turn_drawing(messages, range, items)
        input = @filter ? @filter.turn_drawing(messages, range, items) : messages
        guarded = never(@guard.drawing(@projector.turn_drawing(input, range, items)))
        @gate ? @gate.drawing(guarded) : guarded
      end

      # Whether the registration seeds an instance (#seed).
      def seed? = !@seed.nil?

      # What the session was doing as the instance attached: the
      # registration's seed of +owner+ (the Bridge's copy of its turn state;
      # with a filter, what the filter made of it).
      # @return [Hash, nil]
      def seed(owner)
        value = never(@seed.call(@filter ? @filter.seed(owner) : owner))
        @gate ? @gate.value(value) : value
      end

      private

      def never(value) = @never ? @never.strip(value) : value
    end
  end
end
