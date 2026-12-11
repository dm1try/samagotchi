# frozen_string_literal: true

require "json"
require_relative "../tools/args"
require_relative "../row_refs"

module Samagotchi
  module Plugin
    # A checked tool declaration: what Api#tool, ToolSet#tool and
    # ToolSpec.build make, and what Tools::Registry#register gets
    # (#entry_fields). +schema+ is what reaches the prompt ({name:,
    # description:, parameters:}); the block, preview:, targets: and refs:
    # never do. +declare+ is which toolkits declare it (DECLARE: nil, as a
    # built-in is; :kit, only a kit that adds it; :always, every kit that
    # doesn't remove it: Toolkit::Resolved#declares?). +privilege+ is the
    # bundle privilege the tool declares (`<this bundle>.<action>`,
    # Web::Roles::BUNDLE_NAME's shape; nil, the default, is no privilege:
    # any turn may call it; one keeps the registry entry's participant:
    # :deny, so Guardrails::PairBoundary refuses it on a participant's pair
    # turn before any check or ask).
    class ToolSpec < Data.define(:name, :schema, :label, :preview, :targets, :refs, :block, :declare, :privilege)
      TOOL_NAME = /\A[a-z][a-z0-9_]{0,47}\z/
      PARAM_NAME = /\A[a-z_][a-z0-9_]*\z/i
      # chi.tool(declare:)'s values; nil (omitted) is a built-in's rule.
      DECLARE = %i[kit always].freeze

      # A checked tool declaration from #tool's arguments (Api#tool and
      # ToolSet#tool pass theirs on, so a new keyword is added here).
      # @return [ToolSpec]
      def self.build(name, description, params: {}, schema: nil, label: nil, preview: nil, targets: nil, refs: nil,
                     declare: nil, privilege: nil, participant: nil, &block)
        raise ArgumentError, "tool #{name.inspect} needs a block" unless block

        name = name.to_s
        raise ArgumentError, "tool name #{name.inspect} must be a-z, 0-9 and _ (at most 48)" unless name.match?(TOOL_NAME)
        raise ArgumentError, "tool #{name}: preview must respond to #call" if preview && !preview.respond_to?(:call)
        raise ArgumentError, "tool #{name}: targets must respond to #call" if targets && !targets.respond_to?(:call)
        raise ArgumentError, "tool #{name}: refs must respond to #call" if refs && !refs.respond_to?(:call)
        unless declare.nil? || DECLARE.include?(declare)
          raise ArgumentError, "tool #{name}: declare must be :kit or :always (got #{declare.inspect})"
        end
        # chi.tool(participant:) went (deprecated in 0.204.0): a
        # bundle still passing it fails to load rather than lose the owner's
        # hold on the tool.
        unless participant.nil?
          raise ArgumentError, "tool #{name}: participant: is gone; declare privilege: \"<this bundle>.<action>\" " \
                               "to keep the tool for the owner"
        end

        # The shape only: whether the name is this bundle's own is checked
        # where the bundle is known (Api#tool; this doesn't know it). The
        # require is lazy, as sandbox_spec's file cap asks: a kit that
        # declares no privileged tool never loads Web::Roles.
        privilege = privilege&.to_s
        if privilege && !privilege.match?(bundle_privilege_shape)
          raise ArgumentError, "tool #{name}: privilege must be <bundle>.<action> (got #{privilege.inspect})"
        end

        parameters = schema ? schema_parameters(name, schema) : params_schema(name, params)
        new(name: name, schema: { name: name, description: description.to_s, parameters: parameters },
            label: label&.to_s, preview: preview, targets: targets, refs: refs, block: block, declare: declare,
            privilege: privilege)
      end

      # Web::Roles' bundle-privilege name shape, required lazily: the test
      # kit loads this file for every bundle, and its file count is capped
      # (spec/samagotchi/testing/sandbox_spec.rb) until a tool declares a
      # privilege.
      def self.bundle_privilege_shape
        require_relative "../web/roles"
        Samagotchi::Web::Roles::BUNDLE_NAME
      end

      # Make +bundle+'s tools in +registry+ the +specs+: its tools not in
      # them go; a new one, or one whose schema or label changed, is
      # registered (a changed one again, in its place: Tools::Registry
      # orders bundle tools by bundle and name); an unchanged one is kept
      # as it is, but for its block, preview:, targets:, refs: and
      # participant: (its privilege's), swapped in place, so the next call reads them (a
      # changed declare: is a change: it moves the tool between declared and
      # not): none of them reaches the prompt, so not a change (that
      # would build the prompts again). A name
      # another source has is left out. Called on the turn thread
      # (Engine#apply_staged_tools!).
      # @return [Hash] {changed: Boolean, skipped: [String] (why)}
      def self.apply(registry, bundle, specs, context)
        swap(registry, bundle, specs, context).slice(:changed, :skipped)
      end

      # #apply, keeping how to undo it: undo: puts every entry and field it
      # changed back (a removed Entry, the same object, at its place). A
      # raise half way undoes what it did, then raises.
      # @return [Hash] {changed:, skipped:, undo: (-> { })}
      def self.swap(registry, bundle, specs, context)
        wanted = specs.to_h { |spec| [spec.name, spec] }
        undo = []
        changed = false
        registry.by_source(bundle).each do |entry|
          if (spec = wanted[entry.name]) && unchanged?(spec, entry)
            fields = spec.entry_fields(context).slice(:handler, :preview, :targets, :refs, :participant)
            old = fields.keys.to_h { |key| [key, entry[key]] }
            undo << -> { old.each { |key, value| entry[key] = value } }
            fields.each { |key, value| entry[key] = value }
            next
          end

          at = registry.registered.index(entry)
          registry.unregister(entry.name)
          undo << -> { registry.restore(entry, at: at) }
          changed = true
        end
        skipped = []
        specs.each do |spec|
          if (taken = registry[spec.name])
            skipped << "tool #{spec.name} is already registered (#{taken.source})" unless taken.source == bundle
            next
          end

          registry.register(spec.name, source: bundle, **spec.entry_fields(context))
          undo << -> { registry.unregister(spec.name) }
          changed = true
        end
        { changed: changed, skipped: skipped, undo: -> { undo.reverse_each(&:call) } }
      rescue Exception # rubocop:disable Lint/RescueException -- undo half a swap whatever stopped it
        undo&.reverse_each(&:call)
        raise
      end

      # Whether #swap would change +bundle+'s declared tools (its changed:),
      # asked before anything is applied: an entry of the bundle with no
      # unchanged spec, or a spec of a name no source has. A reload's
      # question before a cache restart (Plugin::Reload).
      # @return [Boolean]
      def self.differs?(registry, bundle, specs)
        wanted = specs.to_h { |spec| [spec.name, spec] }
        return true if registry.by_source(bundle).any? { |entry| !((spec = wanted[entry.name]) && unchanged?(spec, entry)) }

        specs.any? { |spec| registry[spec.name].nil? }
      end

      # An entry #swap keeps in place (its handler swapped): the same
      # schema, label and declare:, none of which the new +spec+ changes.
      def self.unchanged?(spec, entry)
        spec.schema == entry.schema && spec.label == entry.label && spec.declare == entry.declare
      end

      # A tool's result as the model reads it: a String (a ToolResult too,
      # with its images) as it is, a Hash or Array as JSON (its #to_s is
      # Hash#inspect, which changes with the Ruby version), else #to_s.
      def self.result_text(result)
        case result
        when String then result
        when Hash, Array then JSON.generate(result)
        else result.to_s
        end
      rescue JSON::GeneratorError
        result.to_s
      end

      # A tool call's arguments as a plugin sees them: the parsers' args:
      # (a call built without one, in a spec say: the call without its
      # name), string keys, typed by +parameters+, frozen.
      def self.args_of(call, parameters = nil)
        given = call[:args].is_a?(Hash) ? call[:args] : call.reject { |key, _| %i[name args].include?(key) }
        Tools::Args.coerce(given, parameters).freeze
      end

      # A JSON Schema with symbol keys (property names included), as
      # ToolDeclarations::TOOL_SCHEMAS has them.
      def self.symbolize(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_sym, symbolize(item)] }
        when Array then value.map { |item| symbolize(item) }
        else value
        end
      end

      # The parameters object from params: (name => property spec).
      def self.params_schema(name, params)
        raise ArgumentError, "tool #{name}: params must be a Hash" unless params.is_a?(Hash)

        required = []
        properties = params.each_with_object({}) do |(param, spec), acc|
          param = param.to_s
          raise ArgumentError, "tool #{name}: parameter name #{param.inspect} is not a plain word" unless param.match?(PARAM_NAME)
          raise ArgumentError, "tool #{name}: parameter #{param} must be a Hash {type:, description:}" unless spec.is_a?(Hash)

          spec = symbolize(spec)
          required << param if spec.delete(:required) == true
          acc[param.to_sym] = { type: (spec.delete(:type) || "string").to_s, description: spec.delete(:description).to_s }.merge(spec)
        end
        { type: "object", properties: properties, required: required }
      end
      private_class_method :params_schema

      # The parameters object from schema: (a JSON Schema object).
      def self.schema_parameters(name, schema)
        raise ArgumentError, "tool #{name}: schema must be a Hash" unless schema.is_a?(Hash)

        schema = symbolize(schema)
        raise ArgumentError, "tool #{name}: schema must be {type: \"object\", properties: {…}}" unless schema.fetch(:type, "object").to_s == "object"

        properties = schema[:properties] || {}
        raise ArgumentError, "tool #{name}: schema properties must be a Hash" unless properties.is_a?(Hash)

        { type: "object", properties: properties, required: Array(schema[:required]).map(&:to_s) }
          .merge(schema.except(:type, :properties, :required))
      end
      private_class_method :schema_parameters

      # A field by name, as a Hash reads (spec[:schema]; nil for a name it
      # hasn't): bundles read the spec Api.tool_spec gives that way.
      def [](key) = (public_send(key) if members.include?(key))

      # Registry#register's keywords for it: its block wrapped as a handler
      # (typed args, the Context), preview, targets (in the entry's form,
      # (call, surface): a plugin's reads the call only), refs ((call,
      # tool_id): a plugin's two-arg refs: lambda gets the run's id too).
      def entry_fields(context)
        block = self.block
        parameters = schema[:parameters]
        preview = per_call(self.preview, parameters)
        targets = per_call(self.targets, parameters)
        {
          schema: schema, label: label, declare: declare, participant: participant_stance,
          handler: lambda { |call, _kctx|
            result = block.call(ToolSpec.args_of(call, parameters), context)
            ToolSpec.result_text(result)
          },
          preview: preview && ->(call, _surface = nil) { preview.call(call)&.to_s },
          targets: targets && ->(call, _surface = nil) { targets.call(call) },
          refs: refs_per_call(parameters)
        }
      end

      private

      # The registry entry's participant:: a tool that declares a bundle
      # privilege is kept for the owner on a participant's pair turn
      # (whatever Web::Roles::BUNDLE gives a participant: no shipped tool
      # names a privilege a participant holds); :allow otherwise.
      def participant_stance = privilege ? :deny : :allow

      # A plugin's args → value lambda (+fn+) as call → value: it gets the
      # call's typed args (ToolSpec.args_of), as the tool's block does. nil
      # without one.
      def per_call(fn, parameters)
        fn && ->(call) { fn.call(ToolSpec.args_of(call, parameters)) }
      end

      # The refs: lambda as (call, tool_id) → refs: one that takes two args
      # (args, tool_id) gets the run's id (ToolIds, nil when the run has
      # none), the one its handler reads as ctx.tool_id; a one-arg one the
      # args only (RowRefs.call_with_id).
      def refs_per_call(parameters)
        fn = refs
        fn && ->(call, tool_id = nil) { RowRefs.call_with_id(fn, ToolSpec.args_of(call, parameters), tool_id) }
      end
    end
  end
end
