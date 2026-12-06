# frozen_string_literal: true

require_relative "../degrade"
require_relative "../log"
require_relative "../worker_sidecar"
require_relative "audience"

module Samagotchi
  class Bridge
    # The audiences a worker's Bridge serves, and their attached instances
    # (docs/internals/audiences.md). An audience is someone other than the
    # owner who gets a projected, gated copy of the session through the
    # Bridge's audience routes, never the owner's stream. A registration
    # says how to make one (its projector and fold), whom it serves
    # (+viewers+, +active+) and what may reach it (+outputs+); an instance
    # (Bridge::Audience) is attached per viewer (or once, not per viewer)
    # when one is active: on the worker's idle tick (#tick) and on an ask
    # (#ask). With nothing registered nothing is attached: no subscriber on
    # the owner's log, no thread.
    class Audiences
      # A registration (the contract). A shared instance (not per viewer)
      # asks +active+ with nil: whether the audience serves anyone now.
      # +name+ its key and route segment (WorkerSidecar::AUDIENCE_NAME),
      # +version+ an Integer in bridge.json, +per_viewer+ one instance per
      # viewer key or one for all, +role+ an opaque Symbol (the role it
      # serves; no privilege is resolved here), +interest+ the owner event
      # types the feed takes (Strings, or :all; REQUIRED_INTEREST always),
      # +outputs+ the types the gate lets into its log (default drop;
      # turn_settled always), +viewers+ -> [viewer keys] (the tick attaches
      # these), +active+ ->(viewer) { Boolean } (cheap; asked on the tick, at
      # an ask and by the instance's thread), +viewer_valid+ ->(viewer) {
      # Boolean } (a route's viewer's shape), +projector+ ->(viewer) {
      # #event(event) -> [events], #turn_items(messages) -> [items] }, +fold+
      # -> { #apply(event), #items, #state, #settle(turn_id, items),
      # #turn(turn_id) } (#items and #state as plain Hashes/Arrays), +secrets+
      # -> [String] (the owner's literals the gate redacts), +persist+ false
      # (P1), +holds_worker+ whether its streams count as the owner's do
      # (the idle exit, a scratch worker, a schedule's busy check, client
      # activity), +sinks+ the routes it answers, +seed+ nil or ->(viewer,
      # owner) { Hash } (what the session was doing as an instance attached,
      # from +owner+, the Bridge's copy of its turn state: run on the
      # instance's thread, gated, then the fold's #seed).
      Registration = Data.define(:name, :version, :per_viewer, :role, :interest, :outputs, :viewers, :active,
                                 :viewer_valid, :projector, :fold, :secrets, :persist, :holds_worker, :sinks, :seed) do
        def initialize(name:, version:, role:, viewers:, active:, viewer_valid:, projector:, fold:, per_viewer: true,
                       interest: :all, outputs: [], secrets: -> { [] }, persist: false, holds_worker: true,
                       sinks: SINKS, seed: nil)
          raise ArgumentError, "audience name #{name.inspect}" unless name.is_a?(String) && WorkerSidecar::AUDIENCE_NAME.match?(name)
          raise ArgumentError, "audience version #{version.inspect}" unless version.is_a?(Integer)
          raise ArgumentError, "audience role #{role.inspect}" unless role.is_a?(Symbol)
          raise ArgumentError, "persist #{persist.inspect} (P1: false)" unless persist == false

          outputs = Set.new(Array(outputs).map(&:to_s))
          raise ArgumentError, "an audience never outputs #{(outputs & NEVER).to_a.inspect}" if outputs.intersect?(NEVER)

          interest = interest == :all ? :all : (Set.new(Array(interest).map(&:to_s)) | REQUIRED_INTEREST).freeze
          sinks = Array(sinks).map(&:to_sym)
          raise ArgumentError, "audience sinks #{sinks.inspect}" unless (sinks - SINKS).empty?

          super(name: name.dup.freeze, version: version, per_viewer: per_viewer ? true : false, role: role,
                interest: interest, outputs: (outputs | [Audience::TURN_SETTLED.to_s]).freeze, viewers: viewers,
                active: active, viewer_valid: viewer_valid, projector: projector, fold: fold, secrets: secrets,
                persist: persist, holds_worker: holds_worker ? true : false, sinks: sinks.freeze, seed: seed)
        end
      end

      SINKS = %i[stream snapshot turn].freeze
      # What every feed takes: a turn's start and end (settle) and the
      # answer's display (a settle owed to it).
      REQUIRED_INTEREST = Set.new(%w[turn_started turn_completed turn_canceled turn_failed answer_display]).freeze
      NEVER = Set.new(AudienceGate::NEVER).freeze
      # How long an ask waits for an instance's backfill.
      READY_SECONDS = 10.0
      # How long the instance's thread gives one call into an audience's
      # code (an event's projection, gate and fold; a turn's items; the
      # seed) before it is cut (a raise: the instance poisons).
      CALL_BUDGET_SECONDS = 5.0

      # @param poll_interval [Float] how often an instance's thread asks
      #   whether its viewer is still active
      # @param feed_capacity [Integer] each feed's queue
      # @param call_budget [Float] CALL_BUDGET_SECONDS
      def initialize(poll_interval: 1.0, feed_capacity: AudienceFeed::DEFAULT_CAPACITY, call_budget: CALL_BUDGET_SECONDS)
        @poll_interval = poll_interval
        @feed_capacity = feed_capacity
        @call_budget = call_budget
        @registrations = {}
        @instances = {}
        @struck = {}
        @mutex = Mutex.new
        @attach_mutex = Mutex.new
      end

      # @param registration [Registration]
      # @return [self]
      # @raise [ArgumentError] a name already registered
      def register(registration)
        @mutex.synchronize do
          raise ArgumentError, "audience #{registration.name} already registered" if @registrations.key?(registration.name)

          @registrations[registration.name] = registration
        end
        self
      end

      # @return [Registration, nil]
      def fetch(name) = @mutex.synchronize { @registrations[name.to_s] }

      def empty? = @mutex.synchronize { @registrations.empty? }

      # @return [Hash{String => Integer}] bridge.json's audiences
      def to_sidecar = @mutex.synchronize { @registrations.transform_values(&:version) }

      # The Bridge's parts an instance needs (Bridge#initialize).
      # @param event_log [SessionObserver] the owner's
      # @param messages [#call] -> the session's messages now
      # @param stopped [#call] the Bridge's #stopped?
      # @param owner_turn [#call] -> the Bridge's copy of its turn state
      #   ({current_turn:, queued:, pending_question:, continue_offer:}), a
      #   registration's +seed+ reads it
      def bind(event_log:, messages:, stopped:, owner_turn: -> { {} })
        @event_log = event_log
        @messages = messages
        @stopped = stopped
        @owner_turn = owner_turn
        self
      end

      # The attached, open instance for +viewer+, nil for none.
      # @return [Audience, nil]
      def instance(name, viewer)
        registration = fetch(name) or return nil
        found = @mutex.synchronize { @instances[key(registration, viewer)] }
        found unless found&.closed?
      end

      # Attach (idempotent): the open instance, or a new one started; nil
      # when the audience is unknown, the Bridge isn't bound, or it struck
      # out lately.
      # @return [Audience, nil]
      def attach(name, viewer)
        registration = fetch(name) or return nil
        return nil unless @event_log

        id = key(registration, viewer)
        @attach_mutex.synchronize do
          existing = instance(name, viewer)
          return existing if existing
          return nil if struck?(id)

          audience = Audience.new(registration: registration, viewer: registration.per_viewer ? viewer : nil,
                                  event_log: @event_log, messages: @messages, stopped: @stopped,
                                  owner_turn: @owner_turn, call_budget: @call_budget,
                                  poll_interval: @poll_interval, feed_capacity: @feed_capacity,
                                  on_detach: ->(gone, struck_out) { detached(id, gone, struck_out) })
          started = Degrade.call(:bridge, "audience_attach_failed", audience: registration.name) { audience.start }
          @mutex.synchronize { @instances[id] = audience } if started
          started
        end
      end

      # A route's ask: the instance for an active +viewer+, attached now if
      # it isn't (mid-turn too), once its backfill is in; nil (the route
      # refuses) when the viewer isn't active (an instance it had is
      # detached) or it isn't ready in time.
      # @return [Audience, nil]
      def ask(name, viewer)
        registration = fetch(name) or return nil
        unless active?(registration, viewer)
          # One viewer gone ends only their own copy, never a shared one.
          instance(name, viewer)&.detach if registration.per_viewer
          return nil
        end
        audience = attach(name, viewer) or return nil
        audience.ready(READY_SECONDS) ? audience : nil
      end

      # The worker's idle tick: attach each registration's active viewers,
      # detach the instances whose viewer is no longer active.
      def tick
        registrations = @mutex.synchronize { @registrations.values }
        registrations.each do |registration|
          viewers = Degrade.call(:bridge, "audience_viewers_failed", fallback: [], audience: registration.name) do
            Array(registration.viewers.call)
          end
          viewers.each { |viewer| attach(registration.name, viewer) if active?(registration, viewer) }
        rescue StandardError => e
          # An audience never breaks the worker's loop.
          Degrade.note(:bridge, "audience_tick_failed", e, audience: registration.name)
        end
        # Never joined here: the tick runs on the worker's loop, and an
        # instance's thread may be inside a call (up to its budget).
        @mutex.synchronize { @instances.values }.each { |audience| audience.detach(join: false) unless audience.live? }
      end

      # Detach every instance (Bridge#stop): signal all, then join each.
      def stop_all
        all = @mutex.synchronize { @instances.values }
        all.each { |audience| audience.detach(join: false) }
        all.each(&:join)
      end

      private

      def key(registration, viewer) = [registration.name, registration.per_viewer ? viewer : nil]

      def active?(registration, viewer)
        registration.active.call(viewer) == true
      rescue StandardError => e
        Degrade.note(:bridge, "audience_active_failed", e, audience: registration.name)
        false
      end

      def struck?(id)
        until_at = @mutex.synchronize { @struck[id] }
        until_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) < until_at
      end

      def detached(id, gone, struck_out)
        @mutex.synchronize do
          @instances.delete(id) if @instances[id].equal?(gone)
          @struck[id] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Audience::STRIKE_SECONDS if struck_out
        end
      end
    end
  end
end
