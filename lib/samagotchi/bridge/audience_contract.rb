# frozen_string_literal: true

module Samagotchi
  class Bridge
    # What a bundle's audience (chi.audience, docs/plugins.md "Audiences")
    # and core agree on, one Integer for both directions (VERSION): the
    # owner event types a projector may read (INTEREST: their shapes as the
    # input filter passes them) and the types it may emit (OUTPUTS: those
    # the page draws). A bundle passes contract: VERSION; any other is a
    # load error, so its declaration is never registered. Worker#audiences
    # registers the declarations of loaded bundles; without the participants
    # bundle there is no participant audience in bridge.json, so chi web
    # refuses participant readers. A new
    # owner event type changes nothing (interest is opt-in, the gate drops
    # what outputs don't list); a changed shape of a listed type, or a
    # change to either list, bumps VERSION and the shipped bundle together
    # (spec/bridge/audience_contract_spec.rb pins both lists).
    #
    # Where a reply's text may go (REPLY_TEXT): core's text guard
    # (AudienceTextGuard: whole lines, a private key block withheld across
    # chunks and items) reads only a generation_chunk's +text+, an assistant
    # item's +content+ and a drawing's chunk +text+. Reply text a projector
    # puts anywhere else gets only the gate's Redact, which can't see a key
    # block split over two texts: a projector keeps the reply's text in
    # those fields.
    #
    # Light on purpose: Plugin::Api#audience loads it (the testing kit's
    # file budget), never Bridge.
    module AudienceContract
      VERSION = 1

      # The types an audience may emit (a declaration's outputs are a
      # subset): what the page draws.
      OUTPUTS = %w[
        turn_started turn_completed turn_canceled turn_failed verdict_recorded generation_chunk generation_completed
        context_status working_set_updated generation_retrying tool_call_started tool_call_completed turn_enqueued
        turn_dequeued prompt_restored input_merged question_requested question_answered question_cancelled
        continue_offered continue_resolved
      ].freeze

      # The owner event types a projector may read (a declaration's
      # interest is a subset): the outputs' sources and the answer's display.
      INTEREST = (OUTPUTS + %w[answer_display]).freeze

      # The only places core's text guard reads a reply's text (above).
      REPLY_TEXT = { event: %w[generation_chunk text], item: %w[assistant content], drawing: %w[generation_chunk text] }.freeze

      NAME = /\A[a-z][a-z0-9_]*\z/

      # One audience a bundle declared (chi.audience), checked: +role+ is
      # core's (AudienceRoles.role_for!), never the bundle's; +projector+
      # ->(viewer) { obj }, +fold+ -> { obj }, +seed+ nil or ->(viewer,
      # value) { Hash } (Bridge::Audiences::Registration's). Core adds the
      # rest (AudienceRoles.registration).
      Declaration = Data.define(:bundle, :name, :role, :contract, :interest, :outputs, :projector, :fold, :seed) do
        # @raise [ArgumentError] naming the bundle
        def self.build(bundle:, name:, role:, contract:, interest:, outputs:, projector:, fold:, seed: nil)
          name = name.to_s
          problem = AudienceContract.problem(name: name, contract: contract, interest: interest, outputs: outputs,
                                             projector: projector, fold: fold, seed: seed)
          raise ArgumentError, "audience #{name} (bundle #{bundle}): #{problem}" if problem

          new(bundle: bundle.to_s.freeze, name: name.freeze, role: role, contract: contract,
              interest: Array(interest).map(&:to_s).freeze, outputs: Array(outputs).map(&:to_s).freeze,
              projector: projector, fold: fold, seed: seed)
        end
      end

      # What is wrong with a declaration, nil for nothing.
      # @return [String, nil]
      def self.problem(name:, contract:, interest:, outputs:, projector:, fold:, seed:)
        return "a name is a-z, 0-9 and _ (first a-z)" unless NAME.match?(name)
        return "contract #{contract.inspect}, this chi speaks #{VERSION}: upgrade the bundle or chi" unless contract == VERSION
        return "interest is a list of owner event types" unless interest.is_a?(Array) && !interest.empty?
        return "outputs is a list of types" unless outputs.is_a?(Array) && !outputs.empty?

        unknown = interest.map(&:to_s) - INTEREST
        return "interest #{unknown.inspect} is not in the contract (#{VERSION})" unless unknown.empty?

        unknown = outputs.map(&:to_s) - OUTPUTS
        return "outputs #{unknown.inspect} are not in the contract (#{VERSION})" unless unknown.empty?
        return "projector is ->(viewer) { obj }" unless projector.respond_to?(:call)
        return "fold is -> { obj }" unless fold.respond_to?(:call)

        "seed is nil or ->(viewer, value) { Hash }" unless seed.nil? || seed.respond_to?(:call)
      end

      # The audiences the loaded bundles declared (chi.audience), in a
      # worker's Engine: Worker#audiences registers them with its Bridge.
      # A name another bundle took is a load error; the same bundle again
      # (a reload) replaces its own.
      class Declared
        def initialize
          @by_name = {}
          @lock = Mutex.new
        end

        # @raise [ArgumentError] another bundle declared +declaration+'s name
        def check!(declaration)
          taken = fetch(declaration.name)
          return declaration unless taken && taken.bundle != declaration.bundle

          raise ArgumentError, "audience #{declaration.name} (bundle #{declaration.bundle}) is already declared (#{taken.bundle})"
        end

        def declare(declaration)
          check!(declaration)
          @lock.synchronize { @by_name[declaration.name] = declaration }
          nil
        end

        def swap_bundle(bundle, declarations)
          declarations.each { |declaration| check!(declaration) }
          @lock.synchronize do
            declarations.each do |declaration|
              taken = @by_name[declaration.name]
              next unless taken && taken.bundle != declaration.bundle

              raise ArgumentError, "audience #{declaration.name} (bundle #{declaration.bundle}) is already declared (#{taken.bundle})"
            end
            old = @by_name.values.select { |declaration| declaration.bundle == bundle }
            old.each { |declaration| @by_name.delete(declaration.name) }
            declarations.each { |declaration| @by_name[declaration.name] = declaration }
            old
          end
        end

        def restore_bundle(bundle, old) = swap_bundle(bundle, old)

        # @return [Declaration, nil]
        def fetch(name) = @lock.synchronize { @by_name[name.to_s] }

        # @return [Array<Declaration>]
        def all = @lock.synchronize { @by_name.values }

        def names = @lock.synchronize { @by_name.keys }
      end
    end
  end
end
