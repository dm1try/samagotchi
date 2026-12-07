# frozen_string_literal: true

require "json"
require "tmpdir"
require_relative "../audience_roles"
require_relative "../bridge/audience_contract"
require_relative "../bridge/audience_gate"
require_relative "../bridge/audience_pipeline"
require_relative "../bridge/client_event"
require_relative "../bridge/turn_ranges"
require_relative "../speaker"
require_relative "audience_probes"

module Samagotchi
  module Testing
    # What a role sees of a session through a declared audience
    # (chi.audience; docs/bundle-authoring.md, Testing an audience), pure:
    # no Bridge, no thread, no worker. The owner's events, a session's
    # finished turns and the turn state at an attach go through what a
    # worker runs: core's input filter for the role, the bundle's projector,
    # core's text guard, never-list and gate (Bridge::AudiencePipeline,
    # built as Bridge::Audience builds it, so the guard starts blind), into
    # the bundle's fold.
    #
    #   audience = bundle.audience(:participant)        # or Audience.new(declaration)
    #   seen = audience.sees(events: [{ type: :turn_started, ... }, ...], messages: [...])
    #   seen.events, seen.items, seen.state, seen.include?("KEYBODY")
    #   audience.probe   # => [] when no probe leaks (AudienceProbes)
    #
    # Not covered (the Bridge-level specs are): finished turns' drawings
    # (they read the session's files), a join mid-turn, a poison's new
    # generation, the view on disk.
    class Audience
      # The viewer's key (a participant's grant id) and the owner's literal
      # the gate redacts (chi web's token, in a worker).
      VIEWER = "p_0000beef"
      OWNER_SECRET = "owner-token-kit-7d1e0c9a5b3f2468"
      CWD = "/work/project"

      # What the viewer saw: the stream's events, the fold's finished items
      # and state, the seed's value (nil for none).
      Seen = Data.define(:events, :items, :state, :seed) do
        # Whether +text+ is anywhere in it (as JSON).
        def include?(text) = JSON.generate(to_h).include?(JSON.generate(text.to_s)[1...-1])
      end

      # A probe it failed: what leaked and what it should have shown.
      Finding = Data.define(:probe, :leaked, :missing)

      # The role's viewers: always this one.
      Watch = Data.define(:viewer) do
        def active = [{ id: viewer }]
      end

      attr_reader :viewer, :registration

      # @param declaration [Bridge::AudienceContract::Declaration]
      # @param viewer [String]
      # @param cwd [String] the session's folder
      # @param session_dir [String, nil] the session's folder of files (none:
      #   a path that doesn't exist, so nothing is read from it)
      def initialize(declaration, viewer: VIEWER, cwd: CWD, session_dir: nil)
        @viewer = viewer
        dir = session_dir || File.join(Dir.tmpdir, "chi-audience-kit-#{Process.pid}-#{object_id}")
        env = AudienceRoles::Env.new(watch: Watch.new(viewer), cwd: cwd, secrets: -> { [OWNER_SECRET] },
                                     session_dir: -> { dir })
        @registration = AudienceRoles.registration(declaration, env)
      end

      # The viewer's author stamp (Speaker), for their own turns' events.
      def author = Speaker.author_for(@viewer)

      # A fresh attach: the finished turns in +messages+, the seed from
      # +owner+ (the turn state: current_turn, queued, pending_question,
      # continue_offer; nil: none), then the owner's +events+ (symbol or
      # string keys, as the Engine notifies them; begin with a turn_started:
      # the text guard is blind until a turn boundary).
      # @return [Seen]
      def sees(events: [], messages: [], owner: nil)
        attach!
        backfill(messages)
        seed(owner) if owner
        Array(events).each { |event| stream(event) }
        Seen.new(events: @events.dup, items: @fold.items, state: @fold.state, seed: @seed)
      end

      # Each of AudienceProbes' cases through #sees.
      # @return [Array<Finding>] the probes that leaked or hid what they
      #   should show ([]: none)
      def probe(probes = AudienceProbes.all(author: author, owner_secret: OWNER_SECRET))
        probes.filter_map do |probe|
          seen = sees(events: probe.events, messages: probe.messages)
          leaked = probe.never.select { |text| seen.include?(text) }
          missing = probe.must_see.reject { |text| seen.include?(text) }
          Finding.new(probe: probe.name, leaked: leaked, missing: missing) unless leaked.empty? && missing.empty?
        end
      end

      private

      def attach!
        gate = Bridge::AudienceGate.new(outputs: @registration.outputs, secrets: @registration.secrets,
                                        audience: @registration.name, cwd: @registration.cwd)
        @pipeline = Bridge::AudiencePipeline.for(@registration, @viewer, gate: gate)
        @fold = @registration.fold.call
        @events = []
        @seed = nil
      end

      def backfill(messages)
        list = Array(messages)
        Bridge::TurnRanges.of(list).each do |range|
          start = range.opening && range.opening < range.from ? range.opening : range.from
          items = @pipeline.turn_items(list[start...range.to] || [])
          next unless items.is_a?(Array) && !items.empty?

          @pipeline.drawing? ? @fold.settle(range.id, items, drawing: nil) : @fold.settle(range.id, items)
        end
      end

      def seed(owner)
        return unless @pipeline.seed?

        @seed = @pipeline.seed(owner)
        @pipeline.projector.seed(@seed) if @pipeline.projector.respond_to?(:seed)
        @fold.seed(@seed) if @fold.respond_to?(:seed)
      end

      # As Bridge::Audience#handle: ClientEvent, a JSON round trip, the stages.
      def stream(event)
        event = event.transform_keys(&:to_sym)
        input = JSON.parse(JSON.generate(Bridge::ClientEvent.project(event)))
        @pipeline.event(input).each do |out|
          @fold.apply(out)
          @events << out
        end
      end
    end
  end
end
