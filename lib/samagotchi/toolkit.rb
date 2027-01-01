# frozen_string_literal: true

require_relative "config"
require_relative "model_match"
require_relative "tools/builtin_calls"

module Samagotchi
  # A session's toolkit: which of the registered tools its prompts declare
  # (docs/sessions.md, "Toolkits"). Saved in the session file as given
  # ({"name" => "lean", "add" => [], "remove" => []}) when the session is
  # created, kept by continues and forks, and never resolved again from
  # config: a respawned worker declares what the session was created with.
  # A session without one (a file from before toolkits) is on FULL.
  #
  # +name+ names a Kit (the built-ins, config's toolkit.kits, a plugin's
  # chi.toolkit); +add+ and +remove+ are the session's own changes on top
  # (--tool / --no-tool, /toolkit add|remove). #resolve against the kits
  # known gives the Resolved the Registry filters by.
  Toolkit = Data.define(:name, :add, :remove) do
    def initialize(name:, add: [], remove: [])
      super(name: name.to_s.strip, add: Toolkit.tool_names(add), remove: Toolkit.tool_names(remove))
    end

    # @return [Hash] the session file's "toolkit"
    def to_file = { "name" => name, "add" => add, "remove" => remove }

    # The plain form the snapshot and the web carry.
    def to_h = { name: name, add: add, remove: remove }

    # This toolkit with +tool+ declared (/toolkit add): out of +remove+
    # and into +add+, whatever its kit says (an add after a remove
    # declares it).
    def adding(tool)
      tool = tool.to_s
      with(remove: remove - [tool], add: (add + [tool]).uniq)
    end

    # This toolkit with +tool+ removed (/toolkit remove), the other way: a
    # remove is hard (call_tool can't reach it either), also after an add.
    def removing(tool)
      tool = tool.to_s
      with(add: add - [tool], remove: (remove + [tool]).uniq)
    end

    # How the UIs name it: "lean", "lean +web_fetch -memory_write".
    def label = [name, *add.map { |tool| "+#{tool}" }, *remove.map { |tool| "-#{tool}" }].join(" ")

    def full? = name == Toolkit::FULL && add.empty? && remove.empty?

    # The kit +name+ names, from +kits+ (Toolkit.kits), with the session's
    # own +add+ and +remove+ on top. An unknown name, a base that is, or a
    # cycle falls back to FULL with the reason in Resolved#fallback; the
    # saved toolkit is untouched, so a reinstalled bundle gets it back.
    # @param kits [Hash{String => Kit}]
    # @return [Resolved]
    def resolve(kits)
      Toolkit.resolve_kit(name, kits).changed(add: add, remove: remove)
    rescue Toolkit::Unresolved => e
      Toolkit.resolve_kit(Toolkit::FULL, kits).changed(add: add, remove: remove).with(fallback: e.message)
    end
  end

  class Toolkit
    class KitCheckError < StandardError; end

    # The kits a plugin has declared. Reads get one immutable snapshot, while
    # reloads replace a bundle's entries in one assignment.
    class PluginKits
      include Enumerable

      def initialize(kits = [])
        @mutex = Mutex.new
        @kits = Array(kits).dup.freeze
      end

      def concat(kits)
        @mutex.synchronize { @kits = (@kits + Array(kits)).freeze }
        self
      end

      def <<(kit) = concat([kit])

      def to_a = @mutex.synchronize { @kits.dup.freeze }

      def each(&) = to_a.each(&)

      def find(...) = to_a.find(...)

      # Replace one bundle's entries and return the complete old snapshot.
      def swap_bundle(bundle, kits)
        @mutex.synchronize do
          old = @kits
          @kits = (old.reject { |kit| kit.source == bundle } + Array(kits)).freeze
          old
        end
      end

      def restore_bundle(_bundle, old)
        @mutex.synchronize { @kits = Array(old).dup.freeze }
        nil
      end
    end

    FULL = "full"
    LEAN = "lean"
    CHILD = "child"

    # A name that can't be resolved (unknown, a cycle).
    class Unresolved < StandardError; end

    # A toolkit as a session's next turn would declare it (Engine
    # #toolkit_explained): +toolkit+ as saved, +resolved+, the Registry
    # +declared+ entries and the names it leaves out (+left_out+): the ones
    # call_tool reaches (+reachable+) and the ones it removes (+removed+);
    # and whether that isn't what the Registry declares now (+pending+: it
    # applies at the next turn's start).
    Explained = Data.define(:toolkit, :resolved, :declared, :left_out, :reachable, :removed, :pending) do
      def initialize(toolkit:, resolved:, declared:, left_out:, pending:, reachable: [], removed: [])
        super
      end

      # What the prompt carries before the kit's prompt text: the declared
      # names, the tools left out (reachable and removed ones), and, when
      # either list has any, the kit name the line gives. The left-out list
      # is the non-:outside one (a strict closed kit's tools are never
      # named in the prompt, so the key carries only what the prompt does).
      def tools_key
        [declared.map(&:name), left_out, reachable, removed, resolved.groups,
         reachable.empty? && removed.empty? ? nil : resolved.name]
      end

      # What the prompt carries of it, including the kit's prompt text. Two
      # equal keys build the same prompt (/toolkit's "no change", its cost).
      def prompt_key = [*tools_key, resolved.prompt]

      # What the UIs show (the snapshot, command_ran): nil when it declares
      #   every tool on full (full, full +delegate), which has no chip unless
      #   its groups are filtered.
      # +left_out+ is +reachable+ and +removed+ together; +prompt+ (the
      # kit's text) only when the kit has one; +closed+ and +tools+ (the
      # kit's declared names, for the chip's "declares only" line) only
      # when the kit is closed (a `tools:` kit).
      def summary
        return nil if toolkit.name == Toolkit::FULL && left_out.empty? && resolved.fallback.nil? &&
                      resolved.groups == :all

        summary = { name: toolkit.name, label: toolkit.label, left_out: left_out, reachable: reachable,
                    removed: removed, fallback: resolved.fallback, groups: resolved.groups }
        summary.merge!(prompt: resolved.prompt) if resolved.prompt
        if resolved.closed
          summary.merge!(closed: true, tools: declared.map(&:name))
        end
        summary
      end
    end

    # Tool names as a list of unique, stripped strings.
    def self.tool_names(names) = Array(names).map { |tool| tool.to_s.strip }.reject(&:empty?).uniq

    # Group names/globs as a stable list, or :all. Selectors match against
    # the source's declaration-time group snapshot.
    def self.group_names(groups)
      return :all if groups == :all

      Array(groups).map { |group| group.to_s.strip }.reject(&:empty?).uniq.sort.freeze
    end

    # Whether a source group +name+ is one of +selectors+: fnmatch globs in
    # the guardrails rules' grammar (ModelMatch::GLOB_FLAGS: any case,
    # extglob), so `groups: [Chrome]` reaches chrome.
    def self.group_matches?(selectors, name)
      selectors == :all || selectors.any? { |selector| File.fnmatch?(selector, name.to_s, ModelMatch::GLOB_FLAGS) }
    end

    # Why +value+ can't be a kit's groups (a group name or glob, or a list
    # of them), nil when it can (nil too: its base's groups).
    def self.groups_error(value)
      return nil if value.nil? || value.is_a?(String)
      return nil if value.is_a?(Array) && value.all? { |group| group.is_a?(String) || group.is_a?(Symbol) || group.is_a?(Numeric) }

      "groups must be a list of group names or globs"
    end

    # Why +value+ can't be a kit's tools: a list of tool names. A nil value
    # is not a list either.
    def self.tools_error(value)
      return "tools must be a list of tool names" unless value.is_a?(Array) &&
                                                         value.all? { |tool| tool.is_a?(String) || tool.is_a?(Symbol) || tool.is_a?(Numeric) }

      nil
    end

    # config.yml's toolkit.kits.NAME line for a spec whose tools: is
    # invalid (base: and tools: together, or a tools: that isn't a list),
    # nil when it can be: the one wording a worker's warning and a
    # creation's refusal both start with.
    def self.config_tools_error(name, spec)
      return nil unless spec.key?("tools")

      base = spec["base"]
      return "toolkit.kits.#{name}: base: and tools: together" if base.is_a?(String) && !base.strip.empty?

      problem = tools_error(spec["tools"])
      problem && "toolkit.kits.#{name}: #{problem}"
    end

    # config.yml's toolkit.kits.NAME line for a +value+ that can't be its
    # groups (groups_error), nil when it can: the one wording a worker's
    # warning and a creation's refusal both start with.
    def self.config_groups_error(name, value)
      problem = groups_error(value)
      problem && "toolkit.kits.#{name}: #{problem}"
    end

    # A new session refused: its toolkit, or a base it builds on, is a
    # config.yml kit (toolkit.kits) whose groups: isn't a name or a list of
    # them. A session never starts on a reach other than the one written
    # (its base's groups: wider or narrower); the message is the one line
    # every creation surface shows.
    class Refused < StandardError
      # @param toolkit [String] the new session's toolkit name
      # @param problem [String] config_groups_error's line
      def self.for(toolkit, problem) = new("#{problem}; fix config.yml to start a session on toolkit #{toolkit}")
    end

    # Raises Refused when +toolkit+ (a new session's: Session.new_session)
    # names a config kit, or builds on one through its bases, whose
    # groups: is invalid (config_groups_error). Only config.yml's kits are
    # followed: a bundle's (chi.toolkit) refuses at its load, and a name
    # that doesn't resolve stays the worker's warning.
    # @param config [Hash, nil] toolkit.kits (config.yml's by default)
    # @return [Toolkit] +toolkit+
    # @raise [Refused]
    def self.check_new!(toolkit, config: config_kits)
      return toolkit unless toolkit && config.is_a?(Hash)

      name = toolkit.name
      seen = []
      until seen.include?(name) || BUILTIN_KITS.key?(name)
        seen << name
        spec = config[name] || config[name.to_sym]
        break unless spec.is_a?(Hash)

        spec = spec.transform_keys(&:to_s)
        if (problem = config_tools_error(name, spec))
          raise Refused.for(toolkit.name, problem)
        end

        problem = config_groups_error(name, spec["groups"])
        raise Refused.for(toolkit.name, problem) if problem

        # A closed kit declares nothing from a base; the walk stops here.
        break if spec.key?("tools")

        name = (spec["base"] || FULL).to_s
      end
      toolkit
    end

    # A named list of declared tools: +tools+ (:all, every built-in; or the
    # built-in names) when it has no +base+, else its +base+'s with +add+
    # and +remove+. +source+: "core", "config", or the bundle that declared
    # it (chi.toolkit). +prompt+: text the sessions on it get in their
    # system prompt, verbatim (stripped); nil inherits the base's, "" clears
    #   it. +groups+: :all or a sorted list of source group names/globs; nil
    #   inherits the base's.
    #   +description+: optional classifier text; it is not prompt text.
    #   +closed+: true for a kit whose +tools+ is the whole list (a closed
    #   kit: nothing comes from a base, rules 1–6 of the Toolkits docs; set
    #   only by config, memory and bundle kits, never inferred from +tools:).
    Kit = Data.define(:name, :base, :tools, :add, :remove, :source, :prompt, :groups, :description, :closed) do
      def initialize(name:, base: nil, tools: nil, add: [], remove: [], source: "core", prompt: nil, groups: nil,
                     description: nil, closed: false)
        super(name: name.to_s, base: base&.to_s, tools: tools == :all ? :all : Toolkit.tool_names(tools),
              add: Toolkit.tool_names(add), remove: Toolkit.tool_names(remove), source: source.to_s,
              prompt: prompt.is_a?(String) ? prompt.strip.freeze : nil,
              groups: groups.nil? ? nil : Toolkit.group_names(groups),
              description: description.is_a?(String) ? description.strip.freeze : nil,
              closed: closed == true)
      end
    end

    # The longest kit prompt, in characters: it is a cached prefix, not a
    # document (long text belongs in append_system_prompt:).
    PROMPT_MAX = 2000

    # Why +value+ can't be a kit's prompt (text, at most PROMPT_MAX
    # characters once stripped), nil when it can (nil too: no prompt).
    def self.prompt_error(value)
      return nil if value.nil?
      return "prompt must be text" unless value.is_a?(String)

      "prompt is over #{PROMPT_MAX} characters" if value.strip.length > PROMPT_MAX
    end

    DESCRIPTION_MAX = 300

    # Why +value+ can't describe a kit (text, at most DESCRIPTION_MAX
    # characters once stripped), nil when it can (nil too: no description).
    def self.description_error(value)
      return nil if value.nil?
      return "description must be text" unless value.is_a?(String)

      "description is over #{DESCRIPTION_MAX} characters" if value.strip.length > DESCRIPTION_MAX
    end

    # The built-ins `lean` declares: the file and shell tools, memories,
    # the task tools (execute's hand-over, turn notes and task_wait's tail
    # name the trio), questions, web_fetch, and context_read (core notes
    # tell the model to call it).
    LEAN_TOOLS = %w[
      execute read write edit memory_read memory_write task_create task_wait task_get task_list task_stop
      ask_user_question web_fetch context_read
    ].freeze

    BUILTIN_KITS = [
      Kit.new(name: FULL, tools: :all, groups: :all),
      Kit.new(name: LEAN, tools: LEAN_TOOLS, groups: :all),
      # A delegate child: it reports to its parent (send_note; the
      # delegated-by line names it) and leaves memory writes to it, and
      # starts no children of its own, nor asks other sessions (ask_session) or
      # passes a message on to one (forward: its turns are its parent's),
      # nor switches a plugin (plugin_reload refuses a delegate's session:
      # its parent's user switches) (removed: not even through call_tool).
      Kit.new(name: CHILD, base: LEAN, add: %w[send_note],
              remove: %w[memory_write delegate delegate_result ask_session forward plugin_reload])
    ].to_h { |kit| [kit.name, kit] }.freeze

    # What a toolkit declares, the Registry's filter: every registered tool,
    # built-ins and plugin tools (chi.tool) alike (+all_core+, full), or the
    # built-ins in +core+, and every tool an LLM context layer gates
    # (forget_outputs), but for +removed+; +added+ declares any registered
    # tool. A tool it leaves out without removing is reachable through the
    # tool index (Registry#reachable_names). The index's own tools
    # (find_tools, call_tool) are the Registry's to declare. +fallback+: why the session's
    # own toolkit couldn't be resolved (this is FULL then), nil when it was.
    # +prompt+: the kit's prompt text (its own or its base's), nil without.
    # +groups+: :all or the sorted source group names/globs it reaches.
    Resolved = Data.define(:name, :all_core, :core, :added, :removed, :fallback, :prompt, :groups, :closed) do
      def initialize(name:, all_core: false, core: [], added: [], removed: [], fallback: nil, prompt: nil, groups: :all,
                     closed: false)
        super(name: name.to_s, all_core: all_core, core: core.dup.freeze, added: added.dup.freeze,
              removed: removed.dup.freeze, fallback: fallback, prompt: prompt,
              groups: Toolkit.group_names(groups), closed: closed == true)
      end

      KitChange = Data.define(:before, :after)

      # Whether a declared source group is reached by this toolkit.
      def reaches_group?(name) = Toolkit.group_matches?(groups, name)

      # Every built-in, nothing added or removed, no prompt text and no
      # group filter: what no toolkit declares (the Registry's nil). An
      # added tool keeps it a Resolved: full + /toolkit add of a kit-only
      # tool (chi.tool(declare: :kit)) declares it, which nil never does.
      def everything? = all_core && added.empty? && removed.empty? && prompt.nil? && groups == :all

      # Whether the tool index reaches tools the kit leaves out: true for an
      # open kit (today's behaviour); for a closed one, only when call_tool is
      # in the kit's core or added and not removed (nano-lazy). Registry
      # #reachable? returns false when this is false, so a strict closed kit
      # leaves nothing out and declares no find_tools/call_tool.
      def reaches_rest?
        return true unless closed

        !removed.include?(Tools::BuiltinCalls::VIA) &&
          (core.include?(Tools::BuiltinCalls::VIA) || added.include?(Tools::BuiltinCalls::VIA))
      end

      # A plugin tool's declare: (Registry::Entry#declare) picks its rule:
      # :always is declared unless removed, :kit only when added; any other
      # tool by the kit's list (all of them on full). A closed kit answers
      # from its core right after the removed / added / layer checks: rule 3,
      # an :always tool comes in only when listed.
      # @param entry [Tools::Registry::Entry]
      def declares?(entry)
        return false if removed.include?(entry.name)
        return true if added.include?(entry.name) || !entry.layer.nil?
        return core.include?(entry.name) if closed
        return true if entry.declare == :always
        return false if entry.declare == :kit

        all_core || core.include?(entry.name)
      end

      # This with +add+ declared and +remove+ left out, in that order of
      # the kit's own words: a later change wins.
      def changed(add: [], remove: [])
        added = self.added - remove
        removed = self.removed - add
        with(added: (added + add).uniq, removed: (removed + remove).uniq)
      end
    end

    # The session file's "toolkit": a Toolkit, nil for none (a file from
    # before toolkits, or one that isn't a toolkit), which reads as FULL.
    def self.from_file(value)
      case value
      when Hash
        # both-keys: the session file has strings, a caller's hash may have symbols
        name = value["name"] || value[:name]
        return nil if name.to_s.strip.empty?

        # both-keys: the session file has strings, a caller's hash may have symbols
        new(name: name, add: value["add"] || value[:add], remove: value["remove"] || value[:remove])
      when String, Symbol
        value.to_s.strip.empty? ? nil : new(name: value)
      end
    end

    # The toolkit a new session is stored on: config's toolkit.default, or
    # toolkit.child for a delegate child; unset or blank, the key's default
    # (Config::ENTRIES: lean, child). As named: the worker resolves it
    # (plugins' kits load there).
    def self.configured(delegate: false)
      key = delegate ? "toolkit.child" : "toolkit.default"
      name = Config.get(key).to_s.strip
      new(name: name.empty? ? Config.find_by_key(key).default : name)
    end

    # config.yml's toolkit.kits (a map of name => {base:, add:, remove:, groups:}),
    # nil when it has none.
    def self.config_kits
      section = ConfigFile.section("toolkit")
      section.is_a?(Hash) ? section["kits"] : nil
    rescue StandardError
      nil
    end

    # A new session's toolkit from chi --toolkit NAME / --tool / --no-tool
    # (each repeatable, a comma list too): NAME (config's toolkit.default
    # without one) with those tools added and left out; nil when none was
    # given. A tool in both is left out.
    def self.from_flags(name: nil, add: [], remove: [])
      add = split_names(add)
      remove = split_names(remove)
      return nil if name.to_s.strip.empty? && add.empty? && remove.empty?

      base = name.to_s.strip.empty? ? configured.name : name
      new(name: base, add: add - remove, remove: remove)
    end

    def self.split_names(values) = tool_names(Array(values).flat_map { |value| value.to_s.split(",") })
    private_class_method :split_names

    # The toolkit a session is on: its own, or FULL without one.
    def self.of(toolkit) = toolkit || new(name: FULL)

    # What a toolkit change costs the prompt cache (CacheConfirm): the
    # declared tools are the front of every request, so any change to them
    # (or to the not-loaded line) is :full; nil when they stay the same.
    # @param before [Object] what the prompt carries now (Explained#prompt_key)
    # @param after [Object] what it would carry after the change
    def self.cache_cost(before, after) = before == after ? nil : :full

    # @return [Resolved] +name+'s kit through its bases; its prompt is the
    #   kit's own, else its base's ("" clears it: nil)
    # @raise [Unresolved] unknown, or a cycle
    def self.resolve_kit(name, kits, seen = [])
      raise Unresolved, "no toolkit named #{name}" unless (kit = kits[name])
      raise Unresolved, "toolkit #{name}'s bases make a cycle (#{(seen + [name]).join(" → ")})" if seen.include?(name)

      base = if kit.base
               resolve_kit(kit.base, kits, seen + [name])
             else
               Resolved.new(name: name, all_core: kit.tools == :all, core: kit.tools == :all ? [] : kit.tools,
                            groups: kit.groups || (kit.closed ? [] : :all), closed: kit.closed)
             end
      prompt = kit.prompt.nil? ? base.prompt : kit.prompt
      groups = kit.groups.nil? ? base.groups : kit.groups
      base.changed(add: kit.add, remove: kit.remove)
          .with(name: name, prompt: prompt.to_s.empty? ? nil : prompt, groups: groups, closed: base.closed)
    end

    # The keys a config kit entry takes.
    KIT_KEYS = %w[base add remove tools prompt groups description].freeze

    # The kits known: the built-ins, then config's toolkit.kits, then the
    # plugins' (chi.toolkit). A config kit with a built-in's name is left
    # out (one it can't redefine) with a line in +errors+, and so is one
    #   that isn't a {base:, add:, remove:, tools:, prompt:, groups:, description:} map. One with another key
    # (a typo) still loads, with a line naming the key, and
    # so does one whose prompt isn't text or is over PROMPT_MAX characters:
    # without the prompt, with a line saying why. One whose groups: isn't
    # a name or a list (config_groups_error) loads reaching no group, with
    # a line: a session saved on it before the typo (no new one starts on
    # it: check_new!) never reaches wider than written. One with a tools:
    # key is closed: its tools are the list, nothing comes from a base
    # (base + tools: together, or a tools: that isn't a list, leaves it
    # out, with a line); groups: defaults to [] and written groups work,
    # and the kit carries closed: true.
    # @param config [Hash, nil] toolkit.kits
    # @param plugins [Array<Kit>]
    # @param errors [Array<String>] gets a line per kit left out or unknown key
    # @return [Hash{String => Kit}]
    def self.kits(config: nil, plugins: [], errors: [])
      kits = BUILTIN_KITS.dup
      (config.is_a?(Hash) ? config : {}).each do |name, spec|
        name = name.to_s
        if kits.key?(name)
          errors << "toolkit.kits.#{name}: #{name} is a built-in toolkit"
        elsif !spec.is_a?(Hash)
          errors << "toolkit.kits.#{name}: expected {base:, add:, remove:, prompt:, groups:, description:}"
        else
          spec = spec.transform_keys(&:to_s)
          (spec.keys - KIT_KEYS).each do |key|
            errors << "toolkit.kits.#{name}: unknown key #{key} " \
                      "(a kit takes base:, add:, remove:, tools:, prompt:, groups:, description:)"
          end
          if spec.key?("tools")
            if (problem = config_tools_error(name, spec))
              errors << problem
              next
            end
            if (problem = prompt_error(spec["prompt"]))
              errors << "toolkit.kits.#{name}: #{problem}; the kit loads without it"
              spec.delete("prompt")
            end
            if (problem = description_error(spec["description"]))
              errors << "toolkit.kits.#{name}: #{problem}; the kit loads without it"
              spec.delete("description")
            end
            if (problem = config_groups_error(name, spec["groups"]))
              errors << "#{problem}; the kit reaches no tool-index group until it is fixed"
              spec["groups"] = []
            end
            tools = spec["tools"]
            if tools.include?("find_tools") && !tools.include?("call_tool")
              errors << "toolkit.kits.#{name}: find_tools is ignored without call_tool"
              spec["tools"] = tools.reject { |tool| tool == "find_tools" }
            end
            kits[name] = Kit.new(name: name, base: nil, tools: spec["tools"], add: spec["add"],
                                 remove: spec["remove"], prompt: spec["prompt"], groups: spec["groups"],
                                 source: "config", description: spec["description"], closed: true)
            next
          end
          if (problem = prompt_error(spec["prompt"]))
            errors << "toolkit.kits.#{name}: #{problem}; the kit loads without it"
            spec.delete("prompt")
          end
          if (problem = description_error(spec["description"]))
            errors << "toolkit.kits.#{name}: #{problem}; the kit loads without it"
            spec.delete("description")
          end
          if (problem = config_groups_error(name, spec["groups"]))
            errors << "#{problem}; the kit reaches no tool-index group until it is fixed"
            spec["groups"] = []
          end
          kits[name] = Kit.new(name: name, base: spec["base"] || FULL, add: spec["add"], remove: spec["remove"],
                               prompt: spec["prompt"], groups: spec["groups"], source: "config",
                               description: spec["description"])
        end
      end
      plugins.each { |kit| kits[kit.name] ||= kit }
      kits
    end
  end
end

module Samagotchi
  class Toolkit
    module ChangeWords
      module_function

      def explained(before, after)
        added = names(after) - names(before)
        removed = names(before) - names(after)
        parts = []
        hard = after.removed - before.removed
        left = removed - hard
        soft = after.reachable - before.reachable - removed
        parts << "declares #{added.join(", ")}" unless added.empty?
        parts << "leaves out #{left.join(", ")}" unless left.empty?
        parts << "removes #{hard.join(", ")} (call_tool can't reach #{hard.size == 1 ? "it" : "them"})" unless hard.empty?
        parts << "lets call_tool reach #{soft.join(", ")}" unless soft.empty?
        text = after.resolved.prompt
        parts << (text ? "sends its kit's prompt text" : "drops the kit's prompt text") if text != before.resolved.prompt
        parts.concat(group_changes(before.resolved.groups, after.resolved.groups))
        parts << "declares the same tools under its own name" if parts.empty?
        "Switching to #{after.toolkit.label} #{parts.join("; ")}."
      end

      def resolved(before, after)
        return "changes toolkit (which this session is on)" unless before && after
        return "changes toolkit #{before.name}, which this session is on: #{fallback_words(before)}" if after.fallback

        added = after.added - before.added
        added += after.core - before.core unless after.all_core || before.all_core
        left = before.added - after.added
        left += before.core - after.core unless after.all_core || before.all_core
        hard = after.removed - before.removed
        left -= hard
        parts = []
        parts << "declares #{added.uniq.join(", ")}" unless added.empty?
        parts << "leaves out #{left.uniq.join(", ")}" unless left.empty?
        unless hard.empty?
          parts << "removes #{hard.uniq.join(", ")} (call_tool can't reach #{hard.uniq.size == 1 ? "it" : "them"})"
        end
        if after.prompt != before.prompt
          parts << (if after.prompt
                      "its prompt text (#{characters(before.prompt&.length || 0)} → #{characters(after.prompt.length)} characters)"
                    else
                      "drops its kit's prompt text"
                    end)
        end
        parts.concat(group_changes(before.groups, after.groups))
        return "changes toolkit #{after.name}, which this session is on" if parts.empty?

        "changes toolkit #{after.name}, which this session is on: #{parts.join("; ")}"
      end

      def names(explained) = explained.declared.map(&:name)

      def group_changes(before, after)
        return [] if before == after
        return ["reaches all groups"] if after == :all
        return ["limits groups to #{after.empty? ? "none" : after.join(", ")}"] if before == :all

        added = after - before
        removed = before - after
        changes = []
        changes << "reaches groups #{added.join(", ")}" unless added.empty?
        changes << "leaves out groups #{removed.join(", ")}" unless removed.empty?
        changes
      end

      def fallback_words(before)
        "from the next turn this session declares every tool (full) until a version declares #{before.name} again"
      end

      def characters(count) = count.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end
  end
end
