# rubocop:disable Samagotchi/FileSize -- reload source coordination stays in ToolIndex
# frozen_string_literal: true

require "json"
require_relative "args"
require_relative "builtin_calls"
require_relative "index_hint"
require_relative "registry"
require_relative "../config"
require_relative "../log"
require_relative "../token_usage"
require_relative "../tool_declarations"
require_relative "../plugin/tool_spec"

module Samagotchi
  module Tools
    # Read only when a surface is built (#declare, #refresh!): the bundle
    # test kit loads this file for ToolIndex.new and never builds one.
    autoload :ToolSurface, File.expand_path("tool_surface", __dir__)

    # The tools a session knows but doesn't declare one by one, and the two
    # tools that reach them (docs/plugins.md, "Publishing tools to the
    # index"): find_tools, a keyword search that answers each match's
    # inputSchema, and call_tool, which calls one as <group>/<tool>.
    # A source (the mcp bundle, chi.tool_source) publishes its groups (an
    # MCP server each) and runs the calls; the index's own group, chi, is
    # the tools the session's toolkit leaves out but doesn't remove, chi's
    # built-ins and its bundles' (chi.tool) alike (ToolSurface#index_only),
    # and a call_tool of one runs as that tool (#unwrap, before the
    # guardrail gate). The index searches the
    # groups, looks a call's tool up and checks it.
    #
    # What it reads of the session's tools is a ToolSurface, always given:
    # the turn's (TurnContext#surface) on the turn's path (the two tools'
    # handlers, through their ToolContext; call_tool's row and targets,
    # from the row and the gate; #unwrap, #wrap, #deferrable and
    # #unreached_tool, from the runner and the deferred list); one built
    # from the Registry #declare registered in at load and at #refresh!;
    # ToolkitBinding#published's for ctx.load_tools (#deferred_name). None
    # where one is needed raises MissingSurface.
    #
    # The two tools are registered once, after the plugins load, and
    # declared per toolkit (Registry#declared?): when a source registered
    # then, or the toolkit leaves a tool reachable. The search tool's
    # description has the source groups' lines as they were at load and a
    # chi line per toolkit (#refresh!): nothing a source publishes later
    # changes the request's tools, so the prompt cache keeps.
    #
    # They are registry entries of source SOURCE, not "core": a plugin
    # tool's paths (guardrail targets, the row's label and preview, native
    # flat schemas) are the ones call_tool has always had.
    class ToolIndex
      SOURCE = "index"
      FIND_NAME = "find_tools"
      # What an unwrapped call carries as via: too.
      CALL_NAME = BuiltinCalls::VIA
      # Matches a search answers, and names a miss suggests.
      FIND_RESULTS = 5
      CLOSEST = 3
      # A query word in a tool's name (or its group's) counts this many
      # times one in its description.
      NAME_WEIGHT = 3
      PREVIEW_CHARS = 60
      # The index's own group: chi's tools (built-ins and bundles' chi.tool)
      # a toolkit leaves out.
      CHI_GROUP = "chi"
      CHI_SUMMARY = "chi's and its bundles' tools not declared in this session"
      # Group names a source can't publish: the index's own groups'.
      RESERVED_GROUPS = [CHI_GROUP].freeze

      FIND_PARAMS = {
        query: { type: "string", required: true,
                 description: "keywords for what the tool does (\"screenshot page\"); empty lists every tool's name" },
        group: { type: "string", description: "search only this group" }
      }.freeze
      CALL_DESCRIPTION = "Call a tool #{FIND_NAME} found.".freeze
      CALL_PARAMS = {
        tool: { type: "string", required: true, description: "the tool as <group>/<tool>" },
        args: { type: "object", description: "the arguments, per the inputSchema #{FIND_NAME} gave" }
      }.freeze

      # The user changes kits; calls and old deferred references cannot
      # make a source group reachable again.
      class ToolkitGroupRefusal < StandardError
        RULE = "toolkit-group"

        # The refusal of +tool+ under +surface+'s toolkit (a ToolSurface),
        # naming a kit that reaches its group when it can tell
        # (ToolSurface#reaching_kit).
        def self.for(tool, surface)
          new(tool, surface.toolkit, kit: surface.reaching_kit&.call(tool.group))
        end

        def initialize(tool, toolkit, kit: nil)
          @tool = tool
          @toolkit = toolkit.name
          @kit = kit
          super("Error: #{tool.full_name} isn't in this session's toolkit (#{@toolkit}); #{hint}.")
        end

        def stub_description
          "Not available in this session's toolkit (#{@toolkit}); #{hint}."
        end

        private

        def hint
          return "only the user can switch (/toolkit NAME, or a kit that reaches #{@tool.group})" unless @kit

          "only the user can switch (/toolkit #{@kit}, which reaches #{@tool.group})"
        end
      end
      # rubocop:enable Samagotchi/FileSize

      # One tool in the index: +group+/+name+ is what the call tool takes,
      # +schema+ its inputSchema, +acts_as+ the name guardrail rules match
      # (mcp_<server>_<tool>; a bare name the call tool looks up too).
      # +refusal+ is why it can't be called (nil when it can), +mark+ what a
      # search shows beside its name then ("(bad schema)"). +entry+ is the
      # Registry entry of a tool the index's own groups list (nil for a
      # source's). A blank +acts_as+ raises ArgumentError: no rule could
      # match the tool's calls.
      Tool = Data.define(:group, :name, :description, :schema, :acts_as, :refusal, :mark, :entry) do
        def initialize(group:, name:, acts_as:, description: "", schema: nil, refusal: nil, mark: nil, entry: nil)
          raise ArgumentError, "tool #{group}/#{name}: acts_as is blank" if acts_as.to_s.strip.empty?

          super(group: group.to_s, name: name.to_s, description: description.to_s,
                schema: schema || { "type" => "object", "properties" => {} }, acts_as: acts_as.to_s,
                refusal: refusal, mark: mark, entry: entry)
        end

        def full_name = "#{group}/#{name}"
      end

      # A Group's states.
      STATES = %i[ready starting failed needs_user].freeze

      # A search's answer (#find): its text, and the tools it loads on a host
      # that loads tools (+loaded+: the wire names of a keyword answer's
      # callable matches, the ones a request can declare deferred; none for
      # an empty query, a miss or the names listing).
      class FoundText < String
        attr_reader :loaded

        def initialize(text, loaded = [])
          super(text)
          @loaded = loaded.freeze
        end
      end

      # One group of a source's tools (an MCP server): +summary+ its line in
      # the search tool's description (nil: its name and tool count only),
      # +state+ :ready, :starting (its tools may come: a lookup waits) or
      # :failed (+error+ says why), :needs_user (it can't be used until the
      # user does something: +error+ is the source's own line, a sign-in's;
      # a call that names it asks the source's wait first).
      # A group exists before its tools do.
      # Another state, or a tool of another group, raises ArgumentError (a
      # lookup would neither wait on it nor find the tool's source).
      Group = Data.define(:name, :summary, :state, :error, :tools) do
        def initialize(name:, summary: nil, state: :ready, error: nil, tools: [])
          raise ArgumentError, "group #{name}: state must be one of #{STATES.join(", ")}" unless STATES.include?(state)

          tools = Array(tools)
          raise ArgumentError, "group #{name}: tools must be ToolIndex::Tool values" unless tools.all?(Tool)
          if (stray = tools.find { |tool| tool.group != name.to_s })
            raise ArgumentError, "group #{name}: tool #{stray.full_name} belongs to group #{stray.group}"
          end

          summary = summary.to_s.strip
          error = "#{name} needs the user" if state == :needs_user && error.to_s.strip.empty?
          super(name: name.to_s, summary: summary.empty? ? nil : summary, state: state, error: error,
                tools: tools.dup.freeze)
        end

        # The tools the call tool can call.
        def callable = tools.reject(&:refusal)

        # What a search says about a group whose tools can't be called now.
        def note
          case state
          when :failed then "(failed: #{error})"
          when :starting then "(starting, try again)"
          when :needs_user then "(#{error})"
          end
        end
      end

      # What a source (a plugin, chi.tool_source) holds: its groups, which
      # #publish swaps in whole, and how its calls run. Its hooks: +call+
      # (tool, args, ctx) runs a checked call (args typed by the tool's
      # schema; ctx the plugin's Context) and returns its result; +wait+
      # (group) waits for a :starting group's start; +acts_as+ (group, tool)
      # names a tool guardrails see from the names alone (one not listed
      # yet). +prefix+: a bare name with it is taken as an acts_as as given.
      # +label+ is the call tool's row label. +bundle+ names the plugin whose
      # source is in the index.
      class Source
        attr_reader :bundle, :label, :prefix, :context, :groups, :declared_names, :declared_tokens, :declared_groups

        def initialize(label:, call:, acts_as:, bundle: nil, wait: nil, prefix: nil, context: nil)
          raise ArgumentError, "tool_source: call must respond to #call" unless call.respond_to?(:call)
          raise ArgumentError, "tool_source: acts_as must respond to #call" unless acts_as.respond_to?(:call)
          raise ArgumentError, "tool_source: wait must respond to #call" if wait && !wait.respond_to?(:call)

          @bundle = bundle&.to_s
          @label = label.to_s
          @call = call
          @acts_as = acts_as
          @wait = wait
          @prefix = prefix&.to_s
          @context = context
          @groups = [].freeze
          @declared_names = []
          @declared_tokens = 0
          @declared_groups = [].freeze
        end

        def inspect = "#<ToolIndex::Source #{@label} groups=#{@groups.map(&:name).join(",")}>"

        # Make +groups+ the source's: one swap, so a search on another
        # thread sees the old list or the new one, never half.
        # @param groups [Array<Group>]
        def publish(groups)
          groups = Array(groups)
          raise ArgumentError, "publish takes ToolIndex::Group values" unless groups.all?(Group)

          @groups = groups.dup.freeze
          nil
        end

        def run(tool, args) = @call.call(tool, args, @context)

        def wait(group)
          @wait&.call(group)
        rescue StandardError
          nil
        end

        def acts_as(group, tool) = @acts_as.call(group, tool).to_s

        # What ToolIndex#declare registered: the tools' names and their
        # definitions' estimated tokens (the mcp bundle's /mcp says them).
        def declared!(names, tokens, groups)
          @declared_names = names.dup.freeze
          @declared_tokens = tokens
          @declared_groups = groups.dup.freeze
        end
      end

      def initialize
        @sources = [].freeze
        @source_mutex = Mutex.new
        @declared_facts = nil
        # The Registry #declare registered in: the chi group reads it.
        @registry = nil
        # The source groups' lines in the search tool's description, as
        # #declare found them (#find_description).
        @described = {}.freeze
        @declared_group_names = nil
        @dropped = []
        @dropped_mutex = Mutex.new
      end

      # A new source, not in the index yet (Plugin::Api#commit! #add's it).
      def source(**) = Source.new(**)

      def add(source)
        @source_mutex.synchronize { @sources = (@sources + [source]).freeze }
        nil
      end

      # Swap this bundle's source in one locked step, freezing the resulting
      # source list and carrying the facts declared for the session.
      def swap_source(bundle, source)
        @source_mutex.synchronize do
          bundle = bundle.to_s
          index = @sources.index { |item| item.bundle == bundle }
          old = index && @sources[index]
          next old if old.equal?(source)

          updated = @sources.dup
          if index
            source ? updated[index] = source : updated.delete_at(index)
          elsif source
            updated << source
          end
          source&.declared!(*@declared_facts) if @declared_facts
          @sources = updated.freeze
          old
        end
      end

      # Restore the source facts and list as one locked swap.
      def restore_source(bundle, source) = swap_source(bundle, source)

      # @return [Array<Source>] the sources added, in order
      def sources = @sources.dup

      # Every group, now: the index's own (#registry_groups, from
      # +surface+), then the sources'. A source group with a reserved name,
      # or one an earlier group has, is left out of search, lookup and the
      # description (said once per name: a source publishes after load too).
      def all_groups(surface)
        own = registry_groups(surface)
        taken = own.map(&:name) | RESERVED_GROUPS
        sources = @sources
        kept = sources.flat_map(&:groups).select do |group|
          why = if RESERVED_GROUPS.include?(group.name) then "reserved"
                elsif taken.include?(group.name) then "taken by another group"
                end

          dropped(group.name, why) if why
          taken << group.name unless why
          why.nil?
        end
        own + kept
      end

      # The groups +surface+'s toolkit reaches (#all_groups' own, and the
      # source groups #declare found that it reaches).
      def reached_groups(surface)
        groups = all_groups(surface)
        toolkit = surface.toolkit
        return groups if toolkit.nil? || toolkit.groups == :all

        declared = @declared_group_names || groups.reject { |group| own?(group) }.map(&:name)
        groups.select do |group|
          own?(group) || (declared.include?(group.name) && toolkit.reaches_group?(group.name))
        end
      end

      # Register the search and call tools in +registry+, once, after the
      # plugins load (or without them: the tools a toolkit leaves out
      # are reachable either way); +registry+ declares them per toolkit
      # (Registry::Index). A name another tool has is left out (a line in
      # +failures+).
      # @param failures [Guardrails::LoadFailures, nil]
      # @return [Array<String>] the names registered
      def declare(registry, failures: nil)
        @registry = registry
        at_load = ToolSurface.for(registry)
        @described = description_lines(all_groups(at_load).reject { |group| own?(group) }).freeze
        @declared_group_names = @described.keys.freeze
        loaded = registry.registered
        specs = [find_spec(at_load), call_spec]
        declared = specs.filter_map do |spec|
          if (taken = registry[spec.name])
            failures&.add("tool #{spec.name}", "already registered (#{taken.source}); the tool index's is left out",
                          required: false)
            next
          end

          unwrap = (index_calls[:unwrap] if spec.name == CALL_NAME)
          registry.register(spec.name, source: SOURCE, unwrap: unwrap,
                                       **spec.entry_fields(nil).merge(own_fields(spec)))
          spec
        end
        registry.index = Registry::Index.new(source: SOURCE, call_name: CALL_NAME, groups: @declared_group_names,
                                             **index_calls.except(:unwrap), loaded: loaded)
        declared!(declared, ToolSurface.for(registry))
        declared.map(&:name)
      end

      # The Index's lambdas, made here and not in #declare: a lambda keeps
      # the scope it was made in, and #declare's holds the load-time surface
      # and entries, which would keep a reloaded plugin's old handlers (and
      # its classes) alive for the session's life.
      def index_calls
        { deferrable: ->(surface) { deferrable(surface) }, wrap: ->(call, surface) { wrap(call, surface) },
          unreached: ->(name, surface) { unreached_tool(name, surface) }, unwrap: ->(call, surface) { unwrap(call, surface) },
          label: ->(call, surface) { call_label(call, surface) } }
      end
      private :index_calls

      # The search tool's description again for the Registry's toolkit now
      # (ToolkitBinding#apply!, at a turn's start): its chi line follows the
      # toolkit, the source groups' are the ones #declare found.
      def refresh!
        entry = @registry && @registry[FIND_NAME]
        return unless entry&.source == SOURCE

        surface = ToolSurface.for(@registry)
        entry.schema = entry.schema.merge(description: find_description(surface))
        declared!([find_spec(surface), call_spec].select { |spec| @registry[spec.name]&.source == SOURCE }, surface)
      end

      # A checked tool declaration's (Plugin::ToolSpec) definition as
      # the chat path sends it (LLM::ChatLoop#tool_definitions: the chat
      # schema, wrapped as a function), in estimated tokens
      # (TokenUsage::CHARS_PER_TOKEN). The native prompts (Gemma, Qwen)
      # render a flatter schema, so it is an upper bound there.
      def self.spec_tokens(spec)
        function = ToolDeclarations.chat_schemas([spec.schema]).first.slice(:name, :description, :parameters)
        TokenUsage.estimate(JSON.generate({ type: "function", function: function }))
      end

      # Appended to a failure the arguments may cause: the tool's
      # inputSchema, so the next call can fix them (a call guessed without
      # a search).
      def self.schema_note(tool)
        "\n\n#{tool.full_name}'s inputSchema: #{JSON.generate(tool.schema)}"
      end

      # The search tool's description: how to use it, and one line per
      # group from what was known when it was declared (a first-run
      # server's: its name, and its summary if it has one). Never every
      # tool: knowing the names, a model searches less and guesses
      # arguments.
      def find_description(surface)
        "Search tools this session doesn't declare, by keywords. It answers up to #{FIND_RESULTS} tools, each with " \
          "its name (<group>/<tool>) and inputSchema; call one with #{CALL_NAME}. An empty query lists every tool's " \
          "name.\nGroups:\n#{(description_lines(registry_groups(surface, described: true)).values + described_groups(surface).values).join("\n")}"
      end

      # ── Search ──────────────────────────────────────────────────────────

      # The search tool: the best matches with their schemas, or with an
      # empty query every group's tool names. +server+ is the parameter's
      # name before it was +group+: a model that still gives it is told
      # every group was searched. +surface+: the turn's (the handler's).
      # @return [FoundText]
      def find(query, only = nil, surface:, server: nil)
        answer = find_in(query, only, surface)
        return answer unless (only.nil? || only.strip.empty?) && !server.to_s.strip.empty?

        FoundText.new("(searched every group)\n#{answer}", answer.loaded)
      end

      # ── The call ────────────────────────────────────────────────────────

      # A call of the tool +name+ names, with +args+ typed by its schema,
      # run by its source. It fails closed: a tool that isn't the one
      # guardrails were given (#claimed) is refused, and so is one of the
      # index's own (a chi tool runs as itself, #unwrap, or not at all).
      # +surface+: the turn's (the handler's).
      # +rest+: the call's arguments beside tool and args (a model that put
      # a tool's own arguments there, #missing_tool).
      def call(name, args, surface:, rest: {})
        return missing_tool(args, rest, surface) if name.strip.empty?

        tool = lookup(name, surface)
        if tool.is_a?(String)
          # A declared tool #unwrap didn't forward as its arguments weren't
          # an object is told so.
          declared = forwarded_entry(name, surface)
          declared &&= chi_tool(declared)
          return "Error: args must be an object.#{ToolIndex.schema_note(declared)}" if declared && !inner_args(args, declared)

          return tool
        end

        unless claimed(name.strip, surface)&.first == tool.acts_as
          # A bare acts_as of a source with no prefix: guardrails can't
          # name it before its tool is listed (#claimed), so only
          # <group>/<tool> is taken.
          return "Error: call #{name.strip} as #{tool.full_name}" if name.strip == tool.acts_as

          return "Error: the tool list changed while the call waited for its server; call #{tool.full_name} again"
        end
        return "Error: #{tool.full_name} can't be called: #{tool.refusal}" if tool.refusal

        inner = inner_args(args, tool)
        return "Error: args must be an object.#{ToolIndex.schema_note(tool)}" unless inner
        return "Error: #{tool.full_name} can't be called through #{CALL_NAME} here" if tool.entry

        # A publish may drop the group after the lookup.
        source = source_of(tool.group)
        return "Error: the tool list changed and #{tool.group} is gone; search with #{FIND_NAME}" unless source

        source.run(tool, inner)
      end

      # The chi tool a call_tool +call+ names, as the call that runs in its
      # place (ToolRunner#run's first step, before the guardrail gate):
      # built from its arguments as a direct call would be
      # (BuiltinCalls.build), with via: "call_tool". The name is a chi tool
      # (a bare one only while the toolkit reaches it), or chi/<name> for
      # any registered built-in or plugin tool: one the toolkit removes or declares
      # is then refused by its name before the gate (ToolRunner#left_out?),
      # with no hook or card.
      #
      # A tool the turn declares (a built-in, a plugin's, a layer's such as
      # forget_outputs; bare or chi/<name>) runs, under
      # tools.call_tool_declared: forward (the default), as its direct call:
      # no via:, so hooks, rules, approvals and every guardrail boundary
      # see exactly a direct call of it; called_as: "call_tool" keeps on the
      # row and in the log how the model reached it. Under reject it gets
      # via: as above and is refused ("declared; call it directly").
      #
      # Nil, so the call runs as call_tool, when the turn's +surface+
      # doesn't declare call_tool, for an MCP tool, a miss or arguments that
      # aren't an object.
      # @return [Hash, nil]
      def unwrap(call, surface)
        return nil unless surface.declared_entry(CALL_NAME)

        args = call[:args].is_a?(Hash) ? call[:args] : {}
        name = args["tool"].to_s.strip
        tool = lookup_quietly(name, surface)
        if tool.nil? && (declared = forwarded_entry(name, surface))
          inner = inner_args(args["args"], chi_tool(declared))
          return inner && BuiltinCalls.build(declared.name, inner).merge(called_as: CALL_NAME)
        end

        entry = tool&.entry || builtin_named(name, surface)
        return nil unless entry

        inner = inner_args(args["args"], tool)
        inner && BuiltinCalls.build(entry.name, inner).merge(via: CALL_NAME)
      end

      # What tools.call_tool_declared says a call_tool of a declared tool
      # does: :forward or :reject.
      def self.declared_call
        Config.get("tools.call_tool_declared").to_s == "reject" ? :reject : :forward
      end

      # The sources' tools a host that loads tools may declare deferred
      # (Tools::DeferredTools), by their acts_as: callable (no refusal),
      # the only tool with that acts_as, a name Messages takes, and no
      # registered tool's. Sorted by acts_as, so the same index gives the
      # same list in any session and after a respawn.
      # @return [Array<Tool>]
      def deferrable(surface)
        all = all_groups(surface).reject { |group| own?(group) }.flat_map(&:tools)
        reached = reached_groups(surface).reject { |group| own?(group) }.flat_map(&:tools)
        counts = all.map(&:acts_as).tally
        reached.select do |tool|
          tool.refusal.nil? && counts[tool.acts_as] == 1 && tool.acts_as.match?(DEFERRABLE_NAME) &&
            !surface.registered?(tool.acts_as)
        end.sort_by(&:acts_as)
      end

      # The name a request declares +name+'s tool by when it goes out
      # deferred (Tools::DeferredTools): a reachable chi tool's, built-in or
      # plugin (by its name or chi/<name>), a deferrable source tool's acts_as (by it or
      # <group>/<tool>). Nil for any other: declared, removed, unknown, or a
      # source tool that can't be deferred. Never waits for a start.
      # @return [String, nil]
      def deferred_name(name, surface)
        name = name.to_s.strip
        bare = name.delete_prefix("#{CHI_GROUP}/")
        return bare if surface.indexed_entry(bare)

        tool = lookup_quietly(name, surface) or return nil
        return nil if tool.entry || tool.refusal

        deferrable(surface).any? { |t| t.acts_as == tool.acts_as } ? tool.acts_as : nil
      end

      # Finds a source tool regardless of the active toolkit, without
      # waiting for a starting group. Used only to refuse a call or explain
      # a deferred stub for a group the session cannot reach.
      def unreached_tool(name, surface)
        name = name.to_s.strip
        return nil if name.empty?

        groups = all_groups(surface).reject { |group| own?(group) }
        groups.select! { |group| @declared_group_names.include?(group.name) } if @declared_group_names
        tool = tool_in(name, groups)
        return nil unless tool
        return nil if reached_groups(surface).any? { |group| group.name == tool.group }

        tool
      end

      # What a deferred source tool's wire name may be (Messages' tool
      # name rule).
      DEFERRABLE_NAME = /\A[a-zA-Z0-9_-]{1,128}\z/

      # A direct call of a deferrable tool (#deferrable) by its acts_as, as
      # the call_tool call it runs as (ToolRunner#run, under a host that
      # loads tools): the call tool's row, rules and approvals. Nil for any
      # other call.
      # @return [Hash, nil]
      def wrap(call, surface)
        name = call[:name].to_s
        return nil if name.empty? || surface.registered?(name)

        tool = deferrable(surface).find { |t| t.acts_as == name } or return nil
        args = call[:args].is_a?(Hash) ? call[:args] : {}
        BuiltinCalls.build(CALL_NAME, { "tool" => tool.full_name, "args" => args })
      end

      # The call tool's row label for +call+ (a call_tool call): the label
      # of the source whose tool it calls (an MCP server's: "mcp"), nil for
      # a miss or one of the index's own (a chi tool). A tool not indexed
      # yet because its group is :starting (its server still starting) is
      # labelled from the name alone (#claimed_source), as #call_targets
      # names it; a ready group's miss stays nil. +surface+: the turn's (the
      # runner's). Never waits for a start.
      # @return [String, nil]
      def call_label(call, surface)
        args = call[:args].is_a?(Hash) ? call[:args] : {}
        tool = lookup_quietly(args["tool"].to_s, surface)
        source = tool ? source_of(tool.group) : claimed_source(args["tool"].to_s.strip, surface)
        label = source&.label.to_s.strip
        label.empty? ? nil : label
      end

      # The call tool's activity row: <group>/<tool> and its arguments, as
      # +surface+ (the turn's) reaches it.
      def call_preview(args, surface)
        tool = lookup_quietly(args["tool"].to_s, surface)
        name = tool ? tool.full_name : args["tool"].to_s.strip
        inner = tool && inner_args(args["args"], tool)
        inner ? [name, preview(inner)].reject(&:empty?).join(" ") : name
      end

      # What guardrail rules match a call: the tool it calls, by its
      # acts_as, its arguments, and the question's label. A tool not
      # indexed yet (its server still starting) is named from what the
      # model gave (#claimed), so a rule on it fires before the call waits
      # for the server. Nothing for a name that can't be a tool (the call
      # refuses it). +surface+: the turn's (the gate's).
      def call_targets(args, surface)
        name = args["tool"].to_s.strip
        tool = lookup_quietly(name, surface)
        acts_as, label = tool ? [tool.acts_as, "#{tool.group}: #{tool.name}"] : claimed(name, surface)
        return {} unless acts_as

        { acts_as: acts_as, args: inner_args(args["args"], tool) || {}, label: label }.compact
      end

      private

      # The fields +spec+'s tool registers with beside its entry_fields: a
      # handler whose block is given the call's typed args and the turn's
      # surface (its ToolContext's), and call_tool's preview and targets,
      # given the turn's surface by the row and the gate
      # (Registry::Entry#preview_of / #targets_of). Without a surface each
      # raises MissingSurface: none reads the Registry as it is now.
      def own_fields(spec)
        parameters = spec.schema[:parameters]
        args = ->(call) { Plugin::ToolSpec.args_of(call, parameters) }
        fields = { handler: lambda { |call, kctx|
          Plugin::ToolSpec.result_text(spec.block.call(args.call(call), kctx&.surface || raise(MissingSurface)))
        } }
        return fields unless spec.name == CALL_NAME

        fields.merge(preview: ->(call, surface = nil) { call_preview(args.call(call), surface || raise(MissingSurface)) },
                     targets: ->(call, surface = nil) { call_targets(args.call(call), surface || raise(MissingSurface)) })
      end

      # The search tool's declaration, its description read from +surface+
      # (the Registry's now: #declare, #refresh!); its block searches the
      # turn's (own_fields' handler gives it).
      def find_spec(surface) = described_find_spec(find_description(surface))

      # #find_spec from its description: its lambdas are made here, where
      # the surface isn't in scope (a lambda keeps its scope, and the
      # load-time surface holds every entry registered then, a reloaded
      # plugin's old handlers too).
      def described_find_spec(description)
        Plugin::ToolSpec.build(FIND_NAME, description, params: FIND_PARAMS,
                                                           preview: lambda { |args|
                                                             [args["query"].to_s.strip, args["group"] && "in #{args["group"]}"].compact.join(" ")
                                                           }) do |args, turn|
          find(args["query"].to_s, args["group"], server: args["server"], surface: turn)
        end
      end

      # The call tool's declaration; its preview and targets are own_fields'.
      # No label of its own: a row's is the called tool's source's
      # (#call_label), an approval's its targets' (#call_targets).
      def call_spec
        Plugin::ToolSpec.build(CALL_NAME, CALL_DESCRIPTION, params: CALL_PARAMS) do |args, turn|
          call(args["tool"].to_s, args["args"], surface: turn, rest: args.except("tool", "args"))
        end
      end

      # The source whose group +group+ is: nil for the index's own (a
      # reserved name).
      def source_of(group)
        return nil if RESERVED_GROUPS.include?(group)

        sources = @sources
        sources.find { |source| source.groups.any? { |g| g.name == group } }
      end

      def find_in(query, only, surface)
        all = reached_groups(surface)
        searched = all
        if only && !only.strip.empty?
          searched = all.select { |group| group.name == only.strip }
          return FoundText.new("Error: no group #{only.strip}. Groups: #{all.map(&:name).join(", ")}") if searched.empty?
        end
        return FoundText.new(names_text(searched)) if words(query).empty?

        matches = ranked(query, searched.flat_map(&:tools)).take(FIND_RESULTS)
        return FoundText.new("No tool matches \"#{query.strip}\".\n\n#{names_text(searched)}") if matches.empty?

        blocks = matches.map { |tool| match_text(tool, all) }
        unsearched = searched.filter_map { |group| "#{group.name} #{group.note}" if group.tools.empty? && group.note }
        blocks << "Not searched: #{unsearched.join("; ")}." unless unsearched.empty?
        FoundText.new("#{IndexHint::CALL_HINT}\n\n#{blocks.join("\n\n")}",
                      loadable(matches, surface))
      end

      # The wire names of +matches+ a request can declare deferred: a
      # chi tool of the index's own groups by its name, a source's tool by
      # its acts_as when it is #deferrable.
      def loadable(matches, surface)
        sourced = nil
        matches.filter_map do |tool|
          next tool.name if tool.entry
          next if tool.refusal

          sourced ||= deferrable(surface).map(&:acts_as)
          tool.acts_as if sourced.include?(tool.acts_as)
        end
      end

      # What the sources hear of the declared tools (/mcp's last line), the
      # groups +surface+ (the Registry's now) reaches.
      def declared!(specs, surface)
        names = specs.map(&:name)
        tokens = specs.sum { |spec| ToolIndex.spec_tokens(spec) }
        groups = reached_groups(surface).reject { |group| own?(group) }.map(&:name)
        @source_mutex.synchronize do
          @declared_facts = [names.dup.freeze, tokens, groups.dup.freeze].freeze
          @sources.each { |source| source.declared!(*@declared_facts) }
        end
      end

      def described_groups(surface)
        toolkit = surface.toolkit
        return @described unless toolkit && toolkit.groups != :all

        @described.select { |name, _line| toolkit.reaches_group?(name) }
      end

      def own?(group) = RESERVED_GROUPS.include?(group.name)

      # The registered chi tool chi/<name> names (a built-in or a plugin's,
      # never the index's own), reachable or not.
      # A call with no tool name: how to call, and, when the arguments it
      # was given (beside tool and args, then its args: an object or its
      # JSON; the first that fits) are exactly one declared tool's (its required keys there, no
      # key it doesn't take), that tool, to be called directly. Never runs
      # it.
      # @return [String]
      def missing_tool(args, rest, surface)
        text = "Error: #{CALL_NAME} needs tool: \"<name>\" and args: {…}"
        tool = [(rest if rest.is_a?(Hash)), inner_args(args, nil)].lazy.filter_map do |given|
          arguments_of(given, surface) unless given.nil? || given.empty?
        end.first
        return "#{text}." unless tool

        possessive = tool.name.end_with?("s") ? "#{tool.name}'" : "#{tool.name}'s"
        "#{text}; these look like #{possessive} arguments: call #{tool.name}(…) directly."
      end

      # The one tool +surface+ declares (the index's own two aside) whose
      # arguments +given+ can be: every required key there, none it doesn't
      # take. Nil for none or more than one.
      # @return [Tool, nil]
      def arguments_of(given, surface)
        keys = given.keys.map(&:to_s)
        matches = surface.declared.reject { |entry| entry.source == SOURCE }.map { |entry| chi_tool(entry) }.select do |tool|
          properties = tool.schema["properties"].is_a?(Hash) ? tool.schema["properties"].keys : []
          (keys - properties).empty? && (Array(tool.schema["required"]) - keys).empty?
        end
        matches.one? ? matches.first : nil
      end

      # The entry a call_tool of +name+ (bare or chi/<name>) runs as its
      # direct call (#unwrap): a tool +surface+ declares, the index's own
      # two aside, when tools.call_tool_declared is forward. Nil otherwise.
      # @return [Registry::Entry, nil]
      def forwarded_entry(name, surface)
        entry = declared_chi_entry(name, surface)
        entry if entry && ToolIndex.declared_call == :forward
      end

      # The tool +surface+ declares that +name+ (bare or chi/<name>) names,
      # the index's own two aside. Nil for an empty name and any other.
      # @return [Registry::Entry, nil]
      def declared_chi_entry(name, surface)
        bare = name.to_s.strip.delete_prefix("#{CHI_GROUP}/")
        return nil if bare.empty?

        entry = surface.declared_entry(bare)
        entry unless entry.nil? || entry.source == SOURCE
      end

      # +entry+ as a Tool of the index's own group: its schema the one a
      # chat request declares, acting as itself.
      # @return [Tool]
      def chi_tool(entry)
        schema = ToolDeclarations.chat_schemas([entry.schema]).first
        Tool.new(group: CHI_GROUP, name: entry.name, acts_as: entry.name, description: schema[:description].to_s,
                 schema: JSON.parse(JSON.generate(schema[:parameters])), entry: entry)
      end

      def builtin_named(name, surface)
        return nil unless name.start_with?("#{CHI_GROUP}/")

        entry = surface.registered[name.delete_prefix("#{CHI_GROUP}/")]
        entry unless entry.nil? || entry.source == SOURCE
      end

      # The index's own groups: chi, the tools (built-ins and plugin tools)
      # +surface+'s toolkit leaves out but reaches (ToolSurface#index_only;
      # none: no group). Each tool's schema is its registered entry's (a
      # config's execute description included), and it acts as itself.
      # +described+: the group as the search tool's description counts it,
      # without the kit-only tools (chi.tool(declare: :kit)): a search finds
      # them, but registering one changes no declared description.
      # @return [Array<Group>]
      def registry_groups(surface, described: false)
        entries = surface.index_only
        entries = entries.reject(&:kit_only?) if described
        return [] if entries.empty?

        tools = entries.map { |entry| chi_tool(entry) }
        [Group.new(name: CHI_GROUP, summary: CHI_SUMMARY, tools: tools)]
      end

      # One line per group in the search tool's description: its name, its
      # summary and how many tools it can call.
      def description_lines(groups)
        groups.to_h do |group|
          count = group.callable.size
          line = "- #{group.name}"
          line += ": #{group.summary}" if group.summary
          line += " (#{count} tool#{"s" unless count == 1})" unless group.tools.empty?
          [group.name, line]
        end
      end

      # Say once per name that a source's group was left out (#all_groups).
      def dropped(name, why)
        first = @dropped_mutex.synchronize { @dropped.include?(name) ? false : (@dropped << name) }
        return unless first

        Log.warn(:plugins, "tool_group_dropped", group: name, why: why,
                                                 msg: "tool group #{name} is left out of the tool index: #{why}")
      end

      # One match: its name, why it can't be called (if so), its
      # description and schema.
      def match_text(tool, all)
        group = all.find { |g| g.name == tool.group }
        head = [tool.full_name, tool.mark, group&.note].compact.join(" ")
        return "#{head}: #{tool.description}\nIt can't be called: #{tool.refusal}" if tool.refusal

        "#{head}: #{tool.description}\ninputSchema: #{JSON.generate(tool.schema)}"
      end

      # Each group's tool names, one line each.
      def names_text(groups)
        lines = groups.map do |group|
          names = group.tools.map { |tool| [tool.name, tool.mark].compact.join(" ") }
          head = [group.name, group.note].compact.join(" ")
          names.empty? ? head : "#{head}: #{names.join(", ")}"
        end
        "Tools by group (call one as <group>/<tool>; search for its inputSchema):\n#{lines.join("\n")}"
      end

      # +tools+ that share a word with +query+, best first: a word scores
      # its IDF over +tools+ (a word most of them have counts little), times
      # NAME_WEIGHT in the tool's or its group's name. Ties keep the index's
      # order.
      def ranked(query, tools)
        wanted = words(query).uniq
        docs = tools.map { |tool| [words("#{tool.group} #{tool.name}"), words(tool.description)] }
        df = Hash.new(0)
        docs.each { |name, text| (name | text).each { |word| df[word] += 1 } }
        count = tools.size.to_f
        scored = tools.each_with_index.filter_map do |tool, i|
          name, text = docs[i]
          score = wanted.sum do |word|
            idf = Math.log(((count - df[word] + 0.5) / (df[word] + 0.5)) + 1)
            if name.include?(word) then NAME_WEIGHT * idf
            elsif text.include?(word) then idf
            else 0
            end
          end
          [tool, score, i] if score.positive?
        end
        scored.sort_by { |_, score, i| [-score, i] }.map(&:first)
      end

      # Lower-case words, split at camelCase too, a plural's s dropped.
      def words(text)
        text.to_s.gsub(/([a-z0-9])([A-Z])/, '\1 \2').downcase.scan(/[a-z0-9]+/).map do |word|
          word.length > 3 && word.end_with?("s") && !word.end_with?("ss") ? word.chomp("s") : word
        end
      end

      # The Tool +name+ names: <group>/<tool>, or an acts_as looked up as
      # it is (never parsed: group names may hold _, and long names are
      # cut). A miss while a group is starting waits for it (its tools may
      # be the one; for a <group>/ name, that group's start only); then a
      # miss is the error text: a failed group's error, else the closest
      # tools.
      # @return [Tool, String]
      def lookup(name, surface, waited: false)
        name = name.strip
        all = reached_groups(surface)
        tool = all.lazy.filter_map do |group|
          next unless name.start_with?("#{group.name}/")

          rest = name.delete_prefix("#{group.name}/")
          group.tools.find { |t| t.name == rest }
        end.first
        return tool if tool

        same = all.flat_map(&:tools).select { |t| t.acts_as == name }
        return same.first if same.size == 1
        return "Error: #{name} names #{same.map(&:full_name).join(" and ")}; call one as <group>/<tool>" if same.size > 1

        # A chi tool the session declares (a built-in, a plugin's or a
        # layer's such as forget_outputs; bare or chi/<name>) is no starting
        # server's tool: told to call it directly, never matched fuzzily.
        if (declared = declared_chi_entry(name, surface))
          return "Error: #{declared.name} is declared; call it directly"
        end

        # A name with a group's <group>/ waits for that group only; any
        # other name (an acts_as) for every one starting. A group that needs
        # the user, named, is asked too: the user may have done it meanwhile
        # (signed in from another session).
        named = reached_groups(surface).select { |group| name.start_with?("#{group.name}/") }
        starting = (named.empty? ? reached_groups(surface) : named).select { |group| group.state == :starting }
        starting += named.select { |group| group.state == :needs_user }
        unless waited || starting.empty?
          starting.each { |group| source_of(group.name)&.wait(group.name) }
          return lookup(name, surface, waited: true)
        end

        failed = all.find { |group| group.state == :failed && name.start_with?("#{group.name}/") }
        return "Error: MCP server #{failed.name} didn't start: #{failed.error}" if failed

        blocked = all.find { |group| group.state == :needs_user && name.start_with?("#{group.name}/") }
        return "Error: #{blocked.error}" if blocked

        closest = ranked(name, all.flat_map(&:tools)).take(CLOSEST)
        return "Error: no tool #{name}. Search with #{FIND_NAME}." if closest.empty?

        "Error: no tool #{name}. Closest: #{closest.map(&:full_name).join(", ")}"
      end

      # #lookup's tool, without waiting for a start: nil on a miss.
      def lookup_quietly(name, surface)
        tool = lookup(name, surface, waited: true)
        tool.is_a?(Tool) ? tool : nil
      end

      def tool_in(name, groups)
        named = groups.filter_map do |group|
          next unless name.start_with?("#{group.name}/")

          group.tools.find { |tool| tool.name == name.delete_prefix("#{group.name}/") }
        end
        return named.first if named.one?

        same = groups.flat_map(&:tools).select { |tool| tool.acts_as == name }
        same.first if same.one?
      end

      # The acts_as and label +name+ stands for, from the name alone:
      # <group>/<tool> of a known group (the one that has the tool, else the
      # first whose name it starts with), its source naming the acts_as; a
      # bare name of one of the index's own tools (it acts as itself); or a
      # bare name with a source's prefix as it is (no label). Nil for
      # anything else.
      # @return [Array(String, String), Array(String, nil), nil]
      def claimed(name, surface)
        all = all_groups(surface)
        if (own = all.select { |g| own?(g) }.find { |g| g.tools.any? { |t| t.acts_as == name } })
          return [name, "#{own.name}: #{name}"]
        end

        if (group = claimed_group(name, all))
          rest = name.delete_prefix("#{group.name}/")
          # A group of the index's own has no source: its tools act as
          # themselves.
          source = source_of(group.name)
          [source ? source.acts_as(group.name, rest) : rest, "#{group.name}: #{rest}"]
        elsif prefixed_source(name)
          [name, nil]
        end
      end

      # The source +name+ claims from the name alone (#claimed's) while its
      # tool may still come: its group's, by the <group>/ prefix, when that
      # group is :starting; else the first source whose prefix it starts
      # with, when one of that source's groups is :starting. Nil for a group
      # of the index's own, a miss in a group in any other state (ready,
      # failed, needing the user: its tools won't come by themselves) and
      # any other miss.
      def claimed_source(name, surface)
        if (group = claimed_group(name, all_groups(surface)))
          return group.state == :starting ? source_of(group.name) : nil
        end

        source = prefixed_source(name)
        source if source&.groups&.any? { |g| g.state == :starting }
      end

      # The known group +name+ names by its <group>/ prefix: the one that has
      # the tool, else the first whose name it starts with.
      def claimed_group(name, groups)
        named = groups.select { |group| name.start_with?("#{group.name}/") }
        named.find { |g| g.tools.any? { |t| t.name == name.delete_prefix("#{g.name}/") } } || named.first
      end

      def prefixed_source(name) = @sources.find { |source| source.prefix && name.start_with?(source.prefix) }

      # The inner arguments as a Hash typed by +tool+'s schema (a JSON text
      # parsed; untyped without a tool), nil when they aren't an object;
      # none is {}.
      def inner_args(args, tool)
        args = {} if args.nil? || (args.is_a?(String) && args.strip.empty?)
        args = Args.coerce({ "args" => args }, { "properties" => { "args" => { "type" => "object" } } })["args"]
        return nil unless args.is_a?(Hash)

        Args.coerce(args, tool&.schema)
      end

      def preview(args)
        line = args.map { |key, value| "#{key}=#{value.is_a?(String) ? value : JSON.generate(value)}" }.join(" ")
        line = line.gsub(/\s+/, " ")
        line.length > PREVIEW_CHARS ? "#{line[0, PREVIEW_CHARS - 1]}…" : line
      end
    end
  end
end
