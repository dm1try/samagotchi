# frozen_string_literal: true

require_relative "log"
require_relative "memory_paths"
require_relative "model_overlay"
require_relative "muted_memories"
require_relative "toolkit"
require_relative "tools/tool_surface"
require "yaml"

module Samagotchi
  # An Engine's session toolkit: the kits it resolves against, what the
  # session's next turn declares (#explained, the UIs' summary), a plugin's
  # ctx.use_toolkit (#use) and the turn-start apply into the tool Registry
  # (#apply!), with its load warnings said once per process.
  #
  # Its readers off the turn thread (#explained: /toolkit, the snapshot,
  # the plugin host's declared_tools; ctx.load_tools) read #published, the
  # Registry as the turn thread last published it (#publish!: the Engine's
  # build, a turn's start), never the live one. #kits' lazy reads may run
  # on any thread: each one stores what any other would.
  #
  # What it needs from the Engine comes through lookups, called at use.
  class ToolkitBinding
    # @param tools        [#call] → Tools::Registry
    # @param session      [#call] → Session, nil
    # @param state_dir    [#call] → the sessions' state dir (#use saves there)
    # @param can_stage    [#call] → whether a plugin may change the toolkit now
    #   (no turn runs, no model reply yet)
    # @param reset_prompt [#call] → build the system prompts again
    # @param refresh_index [#call] → the tool index's search tool described
    #   for the Registry's toolkit (Tools::ToolIndex#refresh!)
    # @param bundles_hint [#call] → SessionBundles#hint, for a kit that
    #   doesn't resolve: it may be an out bundle's
    # @param emit         [#call] (sink, event) → emits to a turn's sink + observers
    # @param notify       [#call] (text, level, source, extra:) → a notice
    def initialize(tools:, session:, state_dir:, can_stage:, reset_prompt:, emit:, notify:, refresh_index: -> {}, muted: -> { session.call&.muted_memory_names },
                   bundles_hint: -> { "" })
      @tools = tools
      @session = session
      # The memory names the session doesn't see: a kit in one is none of its.
      @muted = muted
      @state_dir = state_dir
      @can_stage = can_stage
      @reset_prompt = reset_prompt
      @refresh_index = refresh_index
      @bundles_hint = bundles_hint
      @emit = emit
      @notify = notify
      # The toolkits plugins declare (chi.toolkit), beside the built-in and
      # config ones (#kits); Plugin::Registries appends or swaps them.
      @plugin_kits = Toolkit::PluginKits.new
      @warned = []
      # The tools #warn_stranded said once.
      @stranded = []
    end

    # @return [Toolkit::PluginKits] the plugins' kits (Plugin::Registries' toolkits:)
    attr_reader :plugin_kits

    # The toolkit the running turn declares, as the UIs name it
    # (Toolkit#label), as #apply! left it: its turn's record keeps it. A kit
    # that didn't resolve reads as full, which the turn runs as. The turn
    # thread's only; nil before the first turn.
    # @return [String, nil]
    attr_reader :applied_label

    # Publish the Registry as it is now (Tools::Registry#snapshot), on the
    # turn thread or at the Engine's build only: after the tool index is
    # declared, after a turn's staged tool sets and its toolkit apply.
    # One assignment of a frozen value.
    # @return [Tools::Registry] the snapshot
    def publish!
      @published = @tools.call.snapshot
    end

    # The Registry as last published (#publish!); before the first publish
    # (a plugin reading while the Engine is built, on its thread), the
    # Registry read now.
    # @return [Tools::Registry]
    def published = @published || @tools.call.snapshot

    # The kits a session's toolkit resolves against: built-ins, config,
    # plugins, then project and system memory kits. Config and memory kits
    # are read once per worker, like the plugins': edits take effect when a
    # new worker reads them.
    # @param errors [Array<String>] gets a line per invalid or skipped kit
    # @return [Hash{String => Toolkit::Kit}]
    def kits(errors = [], plugins: @plugin_kits.to_a)
      @config_kits = Toolkit.config_kits unless defined?(@config_kits)
      memory_kits, memory_errors = memory_kits_for(@session.call)
      errors.concat(memory_errors)
      kits = Toolkit.kits(config: @config_kits, plugins: plugins, errors: errors)
      memory_kits.each do |kit|
        if kits.key?(kit.name)
          errors << "#{MEMORY_KIT_PREFIX}#{kit.name}.md (#{kit.source}): " \
                    "toolkit name is already defined; skipping this memory kit"
        else
          kits[kit.name] = kit
        end
      end
      kits
    end

    # The bundles whose plugins declare kit +name+ and the kits it builds
    # on: what a new session on it needs (SessionManager.spawn_session's
    # kit_bundles:).
    # @return [Array<String>] [] for a kit of no plugin, or an unknown name
    def kit_bundles(name)
      all = kits
      plugins = @plugin_kits.to_a
      chain = []
      while (kit = all[name.to_s]) && !chain.include?(kit)
        chain << kit
        name = kit.base
      end
      (chain & plugins).map(&:source).uniq
    end

    # The session's toolkit resolved (Toolkit::Resolved): what its next
    # turn declares. A plain full toolkit is nil, the Registry's "every
    # tool"; a kit on full's tools with a prompt text is not (its text
    # reaches the prompt).
    def resolved(session, errors = [])
      resolved = Toolkit.of(session&.toolkit).resolve(kits(errors))
      resolved.everything? ? nil : resolved
    end

    # The reload question's lookup: compare exactly the Resolved value that
    # #apply! compares at the next turn's start.
    def plugin_kit_change(bundle, staged)
      session = @session.call
      return nil unless session&.toolkit

      before = Toolkit.of(session.toolkit).resolve(kits)
      plugins = @plugin_kits.to_a.reject { |kit| kit.source == bundle } + Array(staged)
      after = Toolkit.of(session.toolkit).resolve(kits([], plugins: plugins))
      return nil if before == after

      Toolkit::KitChange.new(before: before, after: after)
    end

    # Validate a reload's staged kits against the table that will exist after
    # its swap. Config and memory kits are included, as they are at runtime.
    def validate_plugin_kits(bundle, staged)
      plugins = @plugin_kits.to_a.reject { |kit| kit.source == bundle } + Array(staged)
      all = kits([], plugins: plugins)
      Array(staged).each do |kit|
        Toolkit.resolve_kit(kit.name, all)
      rescue Toolkit::Unresolved => e
        raise Toolkit::KitCheckError, "toolkit #{kit.name}: #{e.message}"
      end
      nil
    end

    # +toolkit+ (the session's by default) as its next turn would declare
    # it (/toolkit, the UIs' chip): the #published Registry read now as a
    # Tools::ToolSurface under that toolkit.
    # @return [Toolkit::Explained]
    def explained(toolkit = nil)
      toolkit ||= Toolkit.of(@session.call&.toolkit)
      resolved = toolkit.resolve(kits)
      filter = resolved.everything? ? nil : resolved
      tools = published
      surface = Tools::ToolSurface.for(tools, toolkit: filter)
      Toolkit::Explained.new(toolkit: toolkit, resolved: resolved, declared: surface.declared,
                             left_out: surface.left_out.reject { |_, reason| reason == :outside }.keys,
                             reachable: surface.index_only.map(&:name),
                             removed: surface.removed, pending: filter != tools.toolkit)
    end

    # The session's toolkit for the UIs (the snapshot, command_ran): nil on
    # full, or with no session.
    def summary
      @session.call && explained.summary
    end

    # The session's toolkit name, nil with no session (ctx.toolkit).
    def name
      session = @session.call
      session && Toolkit.of(session.toolkit).name
    end

    # A plugin's ctx.use_toolkit: put the session on toolkit +name+, saved,
    # when it has no model reply yet and no turn runs (D3: no confirm from
    # plugins), and tell the user as /toolkit would; it applies at the next
    # turn's start.
    # @return [Boolean] whether it was staged
    # @raise [ArgumentError] an unknown toolkit
    def use(name)
      raise ArgumentError, "no toolkit named #{name}" unless kits.key?(name)

      session = @session.call
      return false if session.nil? || !@can_stage.call

      toolkit = Toolkit.new(name: name)
      if session.toolkit == toolkit
        session.save(state_dir: @state_dir.call) if session.choose_toolkit_origin!
        return true
      end

      session.toolkit = toolkit
      session.toolkit_origin = "chosen"
      session.save(state_dir: @state_dir.call)
      @notify.call("toolkit: #{name} from the next turn's start", :info, "toolkit", extra: { toolkit: summary })
      true
    end

    # On mode's suggestion (TurnStages::ToolkitSuggestion#settle), on the turn
    # thread before #apply!: put +session+ on kit +name+ with origin
    # suggested, saved, and tell the user through #use's notice path. Not
    # when the session's toolkit isn't the default any more (a /toolkit or
    # ctx.use_toolkit while it was asked) or the kit is gone.
    # +deferred+: the session already has a model reply, so the switch
    # applies from this turn (and re-reads the whole request).
    # @return [Boolean] whether the session switched
    # @raise the save's error, with the session's toolkit and origin as they were
    def suggest(session, name, confidence:, deferred:)
      return false if session.nil? || session.toolkit_origin != "default" || !kits.key?(name)

      before = [session.toolkit, session.toolkit_origin]
      session.toolkit = Toolkit.new(name: name)
      session.toolkit_origin = "suggested"
      begin
        session.save(state_dir: @state_dir.call)
      rescue StandardError
        # Not saved, not switched: the turn runs the default it has on disk.
        session.toolkit, session.toolkit_origin = before
        raise
      end
      @notify.call(self.class.suggestion_notice(name, confidence, deferred: deferred), :info, "toolkit",
                   extra: { toolkit: explained(session.toolkit).summary })
      true
    end

    # On mode's ask gave the turn no suggestion to judge
    # (TurnStages::ToolkitSuggestion#settle: a timeout, no answer): say, as a warn
    # notice, that +session+ runs its default (not once a toolkit was
    # chosen meanwhile). +why+ is fallback_notice's.
    def fell_back(session, why)
      return if session.nil? || session.toolkit_origin != "default"

      @notify.call(self.class.fallback_notice(Toolkit.of(session.toolkit).name, why), :warn, "toolkit", extra: {})
    end

    # "toolkit: full (no suggestion: System 1 took over 5000 ms) · /toolkit
    # to change"; +why+ follows "no suggestion: ".
    def self.fallback_notice(name, why)
      "toolkit: #{name} (no suggestion: #{why}) · /toolkit to change"
    end

    # "toolkit: smoke (suggested, p=0.71) · /toolkit to change"; a
    # deferred switch says "from this turn".
    def self.suggestion_notice(name, confidence, deferred:)
      when_text = deferred ? " from this turn" : ""
      "toolkit: #{name}#{when_text} (suggested, p=#{format("%.2f", confidence.to_f)}) · /toolkit to change"
    end

    # Resolve the session's toolkit into the Registry, on the turn thread at
    # a turn's start (before its prompt is built), and build the prompts
    # again when what it declares (or its kit's prompt text) changed. A
    # name that doesn't resolve (a typo, an uninstalled bundle) declares
    # everything for now and says so once; the saved toolkit stays as it is.
    # Publishes the Registry it leaves (#publish!).
    # @return [Boolean] whether the declared tools (or the kit's prompt text) changed
    def apply!(session, on_event = nil)
      errors = []
      toolkit = Toolkit.of(session&.toolkit)
      resolved = toolkit.resolve(kits(errors))
      @applied_label = (resolved.fallback ? toolkit.with(name: Toolkit::FULL) : toolkit).label
      warn_unresolved(session, resolved, errors, on_event)
      warn_unknown_groups(resolved, on_event)
      warn_unknown_tools(resolved, @tools.call, on_event)
      resolved = nil if resolved.everything?
      tools = @tools.call
      tools.reaching_kit = ->(group) { reaching_kit(group) }
      changed = resolved != tools.toolkit
      if changed
        tools.toolkit = resolved
        @refresh_index.call
        @reset_prompt.call
      end
      publish!
      warn_stranded(tools)
      changed
    end

    # "web_x isn't declared on toolkit lean, and call_tool can't reach it
    # this session: it arrived after the session's tools were set ·
    # /toolkit add web_x declares it"
    def self.stranded_notice(tool, toolkit)
      "#{tool} isn't declared on toolkit #{toolkit}, and call_tool can't reach it this session: it arrived after " \
        "the session's tools were set · /toolkit add #{tool} declares it"
    end

    # A notice (by its bundle, once per tool and worker) for each plugin
    # tool that arrived mid-session on a kit that leaves it out without
    # the tool index to reach it (Tools::ToolSurface#stranded, the
    # Registry read now under the toolkit #apply! set).
    def warn_stranded(tools)
      surface = Tools::ToolSurface.for(tools)
      (surface.stranded - @stranded).each do |name|
        @stranded << name
        @notify.call(self.class.stranded_notice(name, surface.toolkit.name), :warn,
                     surface.registered[name]&.source.to_s, extra: {})
      end
    end
    private :warn_stranded

    # The first kit that resolves and reaches source group +group+, the
    # user's own (config's, the plugins') before the built-ins, so a hint
    # names "/toolkit web" rather than "full"; nil when none does.
    def reaching_kit(group)
      kits = self.kits
      builtin = Toolkit::BUILTIN_KITS.keys
      kits.keys.sort_by.with_index { |name, i| [builtin.include?(name) ? 1 : 0, i] }.find do |name|
        Toolkit.resolve_kit(name, kits).reaches_group?(group)
      rescue Toolkit::Unresolved
        false
      end
    end

    private

    MEMORY_KIT_PREFIX = "toolkit_"
    MEMORY_KIT_KEYS = %w[base add remove groups description tools].freeze
    MEMORY_KIT_BLOCK = /\A[ \t]*```yaml[ \t]*\r?\n(.*?)\r?\n```[ \t]*\r?\n?\z/m

    # Read once per (folder, muted names): a call before the session exists
    # (no project folder yet) never hides the project's kits afterwards.
    def memory_kits_for(session)
      key = [session&.working_directory, MutedMemories.normalize_list(@muted.call.to_a)]
      @memory_kits = { key => load_memory_kits(*key) } unless @memory_kits&.key?(key)
      @memory_kits[key]
    end

    def load_memory_kits(cwd, muted)
      candidates = []
      errors = []
      scopes = []
      scopes << ["project", MemoryPaths.scope_dir(:project, cwd: cwd)] if cwd
      scopes << ["system", MemoryPaths.scope_dir(:system, cwd: cwd)]
      scopes.each do |scope, dir|
        next unless dir && File.directory?(dir)

        Dir.glob(File.join(dir, "#{MEMORY_KIT_PREFIX}*.md")).sort.each do |path|
          next if ModelOverlay.overlay_file?(path)

          memory_name = File.basename(path, ".md")
          next if MutedMemories.muted?(memory_name, muted)

          kit = read_memory_kit(path, scope, errors)
          candidates << kit if kit
        end
      end
      [candidates, errors]
    end

    def read_memory_kit(path, scope, errors)
      memory_name = File.basename(path, ".md")
      name = memory_name.delete_prefix(MEMORY_KIT_PREFIX)
      return memory_kit_error(errors, memory_name, scope, "toolkit name is empty") if name.empty?

      body = File.read(path, encoding: "UTF-8")
      match = body.match(MEMORY_KIT_BLOCK)
      return memory_kit_error(errors, memory_name, scope, "expected one fenced yaml block") unless match

      spec = YAML.safe_load(match[1], permitted_classes: [], aliases: false)
      return memory_kit_error(errors, memory_name, scope, "yaml block must be a map") unless spec.is_a?(Hash)

      spec = spec.transform_keys(&:to_s)
      if spec.key?("prompt")
        return memory_kit_error(errors, memory_name, scope, "prompt: is not supported in toolkit memories")
      end

      unknown = spec.keys - MEMORY_KIT_KEYS
      if unknown.any?
        return memory_kit_error(errors, memory_name, scope, "unknown key #{unknown.first}")
      end

      if spec.key?("tools")
        base = spec["base"]
        if base.is_a?(String) && !base.strip.empty?
          return memory_kit_error(errors, memory_name, scope, "base: and tools: together")
        end

        problem = Toolkit.tools_error(spec["tools"])
        return memory_kit_error(errors, memory_name, scope, problem) if problem

        tools = spec["tools"]
        if tools.include?("find_tools") && !tools.include?("call_tool")
          errors << "#{memory_name} (memory:#{scope}): find_tools is ignored without call_tool"
          spec = spec.merge("tools" => tools.reject { |tool| tool == "find_tools" })
        end
      end

      description = spec["description"]
      unless spec.key?("description") && !description.nil?
        return memory_kit_error(errors, memory_name, scope, "description is required")
      end
      if (problem = Toolkit.description_error(description))
        return memory_kit_error(errors, memory_name, scope, problem)
      end
      return memory_kit_error(errors, memory_name, scope, "description is required") if description.strip.empty?
      if !spec["base"].nil? && (!spec["base"].is_a?(String) || spec["base"].strip.empty?)
        return memory_kit_error(errors, memory_name, scope, "base must be a toolkit name")
      end
      if %w[add remove].any? { |key| spec.key?(key) && !(spec[key].is_a?(Array) && spec[key].all?(String)) }
        return memory_kit_error(errors, memory_name, scope, "add and remove must be lists of tool names")
      end
      if (problem = Toolkit.groups_error(spec["groups"]))
        return memory_kit_error(errors, memory_name, scope, problem)
      end

      if spec.key?("tools")
        Toolkit::Kit.new(name: name, base: nil, tools: spec["tools"], add: spec.fetch("add", []),
                         remove: spec.fetch("remove", []), groups: spec["groups"], description: description,
                         source: "memory:#{scope}", closed: true)
      else
        Toolkit::Kit.new(name: name, base: spec["base"] || Toolkit::FULL, add: spec.fetch("add", []),
                         remove: spec.fetch("remove", []), groups: spec["groups"], description: description,
                         source: "memory:#{scope}")
      end
    rescue Psych::Exception, SystemCallError, EncodingError => e
      memory_kit_error(errors, memory_name, scope, e.message.lines.first.to_s.strip)
    end

    def memory_kit_error(errors, memory_name, scope, message)
      errors << "#{memory_name} (memory:#{scope}): #{message}"
      nil
    end

    # The toolkit's load warnings, each once per process: a name that
    # didn't resolve, config kits left out.
    def warn_unresolved(session, resolved, errors, on_event)
      lines = errors.dup
      if resolved.fallback
        lines << "#{Toolkit.of(session&.toolkit).label}: #{resolved.fallback}; this session declares every tool (full) " \
                 "until it resolves#{@bundles_hint.call}"
      end
      (lines - @warned).each do |line|
        @warned << line
        Log.warn(:config, "toolkit_unresolved", message: line)
        @emit.call(on_event, { type: :guardrail_warning, message: line, label: "toolkit" })
      end
    end

    def warn_unknown_groups(resolved, on_event)
      return if resolved.groups == :all

      names = @tools.call.index&.groups || []
      unknown = resolved.groups.reject do |selector|
        names.any? { |name| Toolkit.group_matches?([selector], name) }
      end
      unknown.each do |selector|
        line = "#{resolved.name}: group selector #{selector.inspect} matches no group declared at load"
        next if @warned.include?(line)

        @warned << line
        Log.warn(:config, "toolkit_group_unknown", message: line)
        @emit.call(on_event, { type: :guardrail_warning, message: line, label: "toolkit" })
      end
    end

    # The `tools:` warning's line prefix: the config style for a config kit,
    # the memory style for a memory kit, the plugin style for a bundle's.
    def tools_unknown_prefix(resolved)
      kit = kits([])[resolved.name]
      source = kit&.source.to_s
      if source.start_with?("memory:")
        "#{MEMORY_KIT_PREFIX}#{resolved.name}.md (memory:#{source.split(":", 2).last})"
      elsif source == "config"
        "toolkit.kits.#{resolved.name}"
      else
        "chi.toolkit #{resolved.name} (#{source})"
      end
    end
    private :tools_unknown_prefix

    # One line, once per process, per tool a closed kit's `tools:` names that
    # no registered tool has (a typo, a bundle that isn't installed): the
    # kit still loads.
    def warn_unknown_tools(resolved, tools, on_event)
      return unless resolved.closed

      resolved.core.uniq.each do |name|
        next if tools.key?(name)

        line = "#{tools_unknown_prefix(resolved)}: tools names no tool #{name}"
        next if @warned.include?(line)

        @warned << line
        Log.warn(:config, "toolkit_tools_unknown", message: line)
        @emit.call(on_event, { type: :guardrail_warning, message: line, label: "toolkit" })
      end
    end
    private :warn_unknown_tools
  end
end
