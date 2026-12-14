# frozen_string_literal: true

module Samagotchi
  module Tools
    # A reader of the turn's tools (Tools::ToolSurface) given none: a
    # context or call that should carry the turn's carries nothing. Never
    # taken as a failing preview's or targets' (ToolActivity, Guardrails::
    # Targets re-raise it): a rule's acts_as must not silently go missing.
    class MissingSurface < StandardError
      def initialize(msg = "no ToolSurface: the turn's tools are missing (TurnContext#surface)") = super
    end

    # The tools a session offers the model, in declaration order: the
    # built-ins (Tools::Builtins) as registered, then the ones bundles add,
    # by bundle and name. That order doesn't depend on which plugin
    # finished its init first or re-registered a changed tool, so the
    # tool list (part of the prompt's cached prefix) is the same in every
    # session with the same tools. Its readers (the prompt, a turn's
    # loops, the tool index, /toolkit) read the Tools::ToolSurface built
    # from its lists (#entries, #reachable_names, #left_out_names,
    # #removed_names, #stranded_names) under a toolkit and layers.
    class Registry
      # @!attribute name [String]
      # @!attribute schema [Hash] {name:, description:, parameters:}, as in
      #   ToolDeclarations::TOOL_SCHEMAS
      # @!attribute handler [#call] (call, kctx) → the result (a String;
      #   "Error: …" marks a failure); kctx is the KernelLoop's ToolContext
      # @!attribute label [String, nil] the activity line's action ("calling
      #   tool" when nil); ToolActivity knows the built-ins' own
      # @!attribute preview [#call, nil] (call, surface) → the activity line's
      #   params; +surface+ the turn's Tools::ToolSurface (nil: none)
      # @!attribute targets [#call, nil] (call, surface) → what guardrail
      #   rules match. #register takes a one-argument preview or targets
      #   (call only, a plugin's) and gives it this form (.per_call)
      # @!attribute refs [#call, nil] call (and the run's tool id, when it
      #   takes two args: RowRefs.call_with_id) → the row's refs (a
      #   plugin's refs:, RowRefs checks what it gives)
      # @!attribute source [String] "core", or the bundle that added it
      # @!attribute layer [Symbol, nil] the LLM context layer the tool
      #   belongs to (LLMContextStrategy): offered only in a turn running
      #   under it (forget_outputs, :forget); nil: always
      # @!attribute unwrap [#call, nil] (call, surface) → the call it stands
      #   for under the turn's Tools::ToolSurface, run in its place before
      #   the guardrail gate (call_tool on one of chi's own tools:
      #   Tools::ToolIndex#unwrap), or nil to run it as it is; nil on every
      #   other tool
      # @!attribute declare [Symbol, nil] a plugin's chi.tool(declare:):
      #   :kit (declared only by a kit that adds it, never by full's nil),
      #   :always (by every kit that doesn't remove it), nil (the built-ins'
      #   rule: Toolkit::Resolved#declares?)
      # @!attribute participant [Symbol, nil] a plugin tool's: :deny when
      #   it declares a privilege (chi.tool(privilege:): a participant's
      #   pair turn is refused it, Guardrails::PairBoundary), else :allow;
      #   nil (chi's own tools) allows as :allow does
      Entry = Struct.new(:name, :schema, :handler, :label, :preview, :targets, :refs, :source, :layer, :unwrap,
                         :declare, :participant, keyword_init: true) do
        def core? = source == "core"

        # Declared only by a kit that adds it (chi.tool(declare: :kit)).
        def kit_only? = declare == :kit

        # Its preview on +call+ (the row's params), nil without one.
        # +surface+, the turn's Tools::ToolSurface (nil: none), is what
        # call_tool's reads (what the turn reaches: it raises MissingSurface
        # without one); a plugin's ignores it.
        def preview_of(call, surface = nil) = preview&.call(call, surface)

        # Its targets on +call+ (what guardrail rules match), nil without
        # any; +surface+ as #preview_of.
        def targets_of(call, surface = nil) = targets&.call(call, surface)

        # +callable+ as (call, surface) → value, the one form an entry's
        # preview and targets take: a one-argument one (call only) is given
        # the call alone. The arity is read here, once, at registration.
        def self.per_call(callable)
          return callable if callable.nil? || callable.arity != 1

          ->(call, _surface = nil) { callable.call(call) }
        end

        # Offered in a turn under +layers+ (the turn's LLM context layers).
        def offered?(layers) = layer.nil? || Array(layers).include?(layer)
      end

      # What Tools::ToolIndex#declare registered: the entries of +source+
      # are the index's search and call tools, +call_name+ the call tool's
      # name, and +groups+ the source groups registered when the plugins
      # loaded; +loaded+ the entries registered then (nil: whatever is
      # registered now), which alone decide whether the index's tools are
      # needed (Registry#index_needed?). +deferrable+ (surface → the
      # sources' tools a host that loads tools may declare deferred),
      # +wrap+ ((call, surface) → the call_tool call a direct call of one
      # of them runs as, or nil) and +unreached+ ((name, surface) → a
      # source tool the toolkit doesn't reach) are nil when nothing reaches
      # them; +label+ ((call, surface) → a call tool's call's row label:
      # its tool's source's, or nil) is nil when there is none; each is
      # given the turn's Tools::ToolSurface.
      Index = Data.define(:source, :call_name, :groups, :deferrable, :wrap, :unreached, :loaded, :label) do
        def initialize(source:, call_name:, groups:, deferrable: nil, wrap: nil, unreached: nil, loaded: nil, label: nil)
          super(source: source, call_name: call_name, groups: Array(groups).map(&:to_s).uniq.freeze,
                deferrable: deferrable, wrap: wrap, unreached: unreached, loaded: loaded&.dup&.freeze, label: label)
        end

        def unreached_tool(name, surface) = unreached&.call(name, surface)

        def label_of(call, surface) = label&.call(call, surface)
      end

      def initialize
        @entries = {}
        @toolkit = nil
        @index = nil
      end

      # The tool index's declaration (Index), nil without one.
      attr_accessor :index

      # The session's resolved toolkit (Toolkit::Resolved), which the lists
      # below filter by; nil declares every tool (full). The
      # Engine sets it at a turn's start, before the prompt is built, and
      # only there: a request's declared tools never change mid-turn.
      attr_accessor :toolkit

      # Which kit reaches a source group: a lookup (group name → kit name,
      # nil when none does) the Engine sets with the toolkit; a refusal's
      # hint names it.
      attr_accessor :reaching_kit

      # @return [Entry]
      def register(name, schema:, handler:, label: nil, preview: nil, targets: nil, refs: nil, source: "core", layer: nil,
                   unwrap: nil, declare: nil, participant: nil)
        raise ArgumentError, "tool #{name} is already registered" if @entries.key?(name)

        @entries[name] = Entry.new(name: name, schema: schema, handler: handler, label: label,
                                   preview: Entry.per_call(preview), targets: Entry.per_call(targets), refs: refs,
                                   source: source, layer: layer, unwrap: unwrap, declare: declare,
                                   participant: participant)
      end

      # Remove a tool (a plugin's tool set changed after load).
      # @return [Entry, nil] the removed entry
      def unregister(name) = @entries.delete(name.to_s)

      # Put back an Entry #unregister removed, at +at+ in the registration
      # order (a swap's undo: Plugin::ToolSpec.swap).
      # @return [Entry]
      def restore(entry, at: @entries.size)
        raise ArgumentError, "tool #{entry.name} is already registered" if @entries.key?(entry.name)

        @entries = @entries.to_a.insert(at.clamp(0, @entries.size), [entry.name, entry]).to_h
        entry
      end

      # After +source+'s tools were swapped: the index's load-time entries
      # (Index#loaded) hold +source+'s entries now, in the place of its old
      # ones (last when it had none), as if this version had loaded at the
      # start; the others are kept. So no old Entry (its handler, its
      # classes) stays referenced, and a tool the new version added isn't
      # stranded (#stranded_names). Nothing to do without an index or loaded.
      # @return [Index, nil] the index before (a swap's undo sets it back)
      def refresh_index_loaded!(source)
        previous = @index
        return previous unless previous&.loaded

        old = previous.loaded
        kept = old.reject { |entry| entry.source == source }
        first = old.index { |entry| entry.source == source }
        at = first ? old[0...first].count { |entry| entry.source != source } : kept.size
        @index = Index.new(**previous.to_h, loaded: kept.insert(at, *by_source(source)))
        previous
      end

      # @return [Entry, nil] whatever the turn offers
      def [](name) = @entries[name.to_s]

      def key?(name) = @entries.key?(name.to_s)

      # The tools +toolkit+ (the session's by default) leaves out of a turn
      # under +layers+. The tool index's own aren't, unless it removes them:
      # they are declared when there is something to reach.
      # @return [Array<String>] in declaration order
      def left_out_names(layers: [], toolkit: @toolkit)
        ordered(@entries.values.select { |entry| left_out?(entry, layers, toolkit) }).map(&:name)
      end

      # The tools +toolkit+ leaves out of a turn under +layers+ that the tool
      # index reaches (call_tool), built-ins and plugin tools alike: not in
      # its kit's list, but not removed either (remove:, --no-tool, /toolkit
      # remove), with call_tool itself declared. Never the index's own.
      # @return [Array<String>] in declaration order
      def reachable_names(layers: [], toolkit: @toolkit)
        return [] unless call_offered?(toolkit)

        ordered(@entries.values.select { |entry| reachable?(entry, layers, toolkit) }).map(&:name)
      end

      # The tools +toolkit+ removes from a turn under +layers+ (remove:,
      # --no-tool, /toolkit remove): only the user brings them back.
      # @return [Array<String>] in declaration order
      def removed_names(layers: [], toolkit: @toolkit)
        return [] if toolkit.nil?

        ordered(@entries.values.select { |entry| entry.offered?(layers) && toolkit.removed.include?(entry.name) })
          .map(&:name)
      end

      # The tools +toolkit+ leaves out of a turn under +layers+ that a
      # plugin registered after the index was declared (chi.replace_tools)
      # and that nothing reaches: call_tool isn't declared (the index's
      # need is the load-time one, so the declared tools don't grow
      # mid-session), nor removed by the user. /toolkit add declares one.
      # @return [Array<String>] in declaration order
      def stranded_names(layers: [], toolkit: @toolkit)
        return [] if @index&.loaded.nil? || toolkit.nil? || toolkit.removed.include?(@index.call_name)
        return [] if call_offered?(toolkit)

        loaded = @index.loaded.map(&:name)
        ordered(@entries.values.select { |entry| !loaded.include?(entry.name) && reachable?(entry, layers, toolkit) })
          .map(&:name)
      end

      # Every entry registered now, declared or not, in registration order.
      # @return [Array<Entry>]
      def registered = @entries.values

      # Every tool +source+ registered, declared or not (a plugin's tool set
      # changing: Plugin::ToolSpec.apply).
      # @return [Array<Entry>]
      def by_source(source) = @entries.values.select { |entry| entry.source == source }

      # The tools a turn offers is per turn: +layers+, the turn's LLM
      # context layers (LLMContextStrategy), adds the tools gated by them.
      # Without layers (none, the default) the list is what it always was.
      # @return [Array<String>] in declaration order
      def names(layers: [], toolkit: @toolkit) = entries(layers: layers, toolkit: toolkit).map(&:name)

      # @return [Array<Entry>] in declaration order: the ones the turn's
      #   layers offer and the session's toolkit declares
      #   (+toolkit+: another one's, for what a change would declare)
      def entries(layers: [], toolkit: @toolkit)
        ordered(@entries.values.select { |entry| entry.offered?(layers) && declared?(entry, toolkit) })
      end

      def freeze
        @entries.freeze
        super
      end

      # A frozen copy of its entry set, with its toolkit, reaching_kit and
      # index as they are now (ToolkitBinding#publish!, on the turn thread):
      # registering or unregistering here leaves it as it was. Shallow: the
      # Entry Structs are this Registry's own, their fields set in place on
      # the turn thread (Plugin::ToolSpec.apply, ToolIndex#refresh!).
      # @return [Registry]
      def snapshot
        copy = dup
        copy.instance_variable_set(:@entries, @entries.dup)
        copy.freeze
      end

      private

      # Declared by +toolkit+ (nil: every tool but a kit-only one, full).
      # The tool index's tools are declared when they reach something,
      # whatever the toolkit: a source registered at load, or a tool it
      # leaves out but doesn't remove (#index_needed?); unless it removes them.
      def declared?(entry, toolkit = @toolkit)
        if index_entry?(entry)
          !toolkit&.removed&.include?(entry.name) && index_needed?(toolkit)
        elsif toolkit.nil?
          !entry.kit_only?
        else
          toolkit.declares?(entry)
        end
      end

      def index_entry?(entry) = !@index.nil? && entry.source == @index.source

      # From what the plugins registered at load (Index#loaded) and the
      # toolkit alone, so the declared tools stay the same for a session's
      # life: a plugin tool registered later on a kit that leaves it out
      # doesn't bring find_tools and call_tool in (#stranded_names). A tool
      # left out counts only while call_tool can reach it (not removed).
      def index_needed?(toolkit)
        return true if reached_groups?(toolkit)
        return false if toolkit&.removed&.include?(@index.call_name)

        index_reaches?(toolkit)
      end

      # Whether the index's tools would reach something under +toolkit+,
      # removed or not: a source registered at load, or a tool (a built-in
      # or a plugin's) the toolkit leaves out without removing it; never a
      # kit-only one alone (#counts_for_index?).
      def index_reaches?(toolkit)
        reached_groups?(toolkit) ||
          (@index.loaded || @entries.values).any? { |entry| counts_for_index?(entry, [], toolkit) }
      end

      def reached_groups?(toolkit)
        @index.groups.any? { |name| toolkit.nil? || toolkit.reaches_group?(name) }
      end

      # Not declared by +toolkit+ under +layers+. An index tool counts only
      # when the toolkit removes it and it would reach something (full with
      # --no-tool call_tool and no MCP server leaves nothing out). A
      # kit-only tool a kit doesn't add is in no kit, not left out of one:
      # it counts only when removed, so no prompt's not-loaded line (nor
      # full's chip) names it; call_tool still reaches it (#reachable?).
      def left_out?(entry, layers, toolkit)
        return false unless entry.offered?(layers) && !declared?(entry, toolkit)
        return toolkit&.removed&.include?(entry.name) == true if entry.kit_only?
        return true unless index_entry?(entry)

        toolkit&.removed&.include?(entry.name) == true && index_reaches?(toolkit)
      end

      # A tool +toolkit+ leaves out of a turn under +layers+ without removing
      # it, which call_tool reaches: a built-in or a plugin's, never one of
      # the index's own (they are declared when they reach something) or a
      # layer's (always declared). On the nil toolkit (full) only a
      # kit-only tool is: full declares every other one. A strict closed kit
      # reaches nothing (#reaches_rest? false: a kit whose call_tool is not
      # in its core or added, not removed): nothing is reachable.
      def reachable?(entry, layers, toolkit)
        return false if index_entry?(entry) || !entry.layer.nil? || !entry.offered?(layers)
        return entry.kit_only? if toolkit.nil?
        return false unless toolkit.reaches_rest?

        !toolkit.removed.include?(entry.name) && !toolkit.declares?(entry)
      end

      # A tool that brings the index's own tools into a session that would
      # have none (#index_reaches?): one #reachable? reaches, but never a
      # kit-only one, so registering one changes no session's declared
      # tools.
      def counts_for_index?(entry, layers, toolkit) = reachable?(entry, layers, toolkit) && !entry.kit_only?

      # Whether +toolkit+ declares the index's call tool.
      def call_offered?(toolkit)
        entry = @index && self[@index.call_name]
        !entry.nil? && declared?(entry, toolkit)
      end

      def ordered(entries)
        core, added = entries.partition(&:core?)
        core + added.sort_by { |entry| [entry.source.to_s, entry.name] }
      end
    end
  end
end
