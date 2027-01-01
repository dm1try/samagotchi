# frozen_string_literal: true

require "json"
require_relative "../tools/tool_path"
require_relative "../tools/memory"
require_relative "../tool_declarations"
require_relative "../tools/tool_index"
require_relative "../log"
require_relative "model_size"
require_relative "outside"
require_relative "shell_git_dirs"
require_relative "shell_lex"
require_relative "read_only_shell"
require_relative "shell_paths"
require_relative "rm_targets"
require_relative "chi_dirs"
require_relative "path_resolve"
require_relative "../memory_paths"
require_relative "../redacted_inspect"

module Samagotchi
  module Guardrails
    # What a tool call acts on, resolved the way the tools resolve it: the
    # shell command, absolute paths (against Dir.pwd, as the file tools have
    # no cwd:), the directory a command runs in, its repo root, and whether
    # a path leaves the session's repo (Outside: the context cwd's repo
    # root, the cwd when there is no repo; not the call's own cwd:). A
    # path whose `..` climbs out of a symlinked dir's target is in #paths
    # twice: lexically and as the kernel opens it (.absolutes).
    class Targets
      include RedactedInspect # @env: the call's env: may hold a secret

      SHELL_TOOLS = %w[execute task_create].freeze
      PATH_TOOLS = %w[write edit read memory_write].freeze

      # chi's own tools, by name, whether this session has them or not.
      CORE_TOOLS = ToolDeclarations::BUILTIN_SCHEMAS.map { |schema| schema[:name] }.freeze

      attr_reader :tool, :command, :paths, :cwd, :repo_root

      # @return [Hash{String=>String}] the variables a task_create call's
      #   env: sets for its command ({} for none, and for every other tool)
      attr_reader :env

      # Variables that change what a command's words run or where its cd
      # goes, under every shell chi may use or in the programs it runs: a
      # startup file (BASH_ENV, ENV), an exported function (BASH_FUNC_…), a
      # cd search path, word splitting, shell options, a library loaded into
      # every program, git config or a diff program that runs (and the rest
      # of git's config variables: ShellGitDirs::CONFIG_ENV). A call whose
      # env: sets one is never read-only (.redefines_shell?). PATH is not
      # one (the tool's own description suggests it); nor are
      # PROMPT_COMMAND (interactive shells only) and ZDOTDIR (zsh in sh
      # emulation reads no rc files).
      SHELL_REDEFINING_ENV = %w[BASH_ENV ENV CDPATH IFS SHELLOPTS BASHOPTS LD_PRELOAD LD_AUDIT
                                DYLD_INSERT_LIBRARIES GIT_EXTERNAL_DIFF GIT_CONFIG_PARAMETERS
                                GIT_CONFIG_COUNT].freeze
      SHELL_REDEFINING_PREFIX = "BASH_FUNC_"

      # @return [String, nil] the call's repository (Context#repo: its
      #   common git dir, shared by its worktrees): what a "this repo"
      #   approval is kept for
      attr_reader :repo

      # @return [String] the session's repo root (the context cwd's; the cwd
      #   outside a repo): what outside_repo measures from. repo_root is the
      #   call's (its own cwd: for shell and plugin tools).
      attr_reader :session_root

      # @return [String, nil] the effective model: its bare name (no host
      #   prefix) and its key (ModelOverlay.key_for), for a rule's models:
      attr_reader :model_name, :model_key

      # @return [Hash, nil] a plugin tool's arguments, for an approval of a
      #   call whose targets name no command or path: its targets:' args:
      #   when given (the arguments it acts with, a dispatcher's inner
      #   ones), else call[:args]; nil for chi's own tools
      attr_reader :args

      # @return [String, nil] the tool a plugin tool's call acts as (its
      #   targets:' acts_as:, an MCP tool behind call_tool): a rule's tool:
      #   matches it as well as the call's name. Never a core tool's or
      #   another bundle's (.plugin_targets drops those). #tool stays the
      #   call's name.
      attr_reader :acts_as

      # @return [Symbol, nil] a plugin tool's participant: (its registered
      #   entry's: :deny for a chi.tool(privilege:) one, else :allow; :deny too when the tool its
      #   call acts as is: .participant_of); nil for chi's own tools and
      #   for a call no entry answers. Guardrails::PairBoundary refuses a
      #   :deny one on a participant's turn.
      attr_reader :participant

      # @return [String, nil] what a plugin tool's targets: says to name the
      #   call by in the approval question (label:, "github: x"), in place of
      #   the tool's registered label; display only (no rule or approval key
      #   reads it)
      attr_reader :label

      # @return [Boolean] whether the call writes the paths its targets name:
      #   chi's own write, edit and memory_write, and a plugin tool whose
      #   targets: say writes: true (a literal true only). The checks that
      #   guard a write (ProtectedPaths, ChildBoundary) ask this rather than
      #   the tool's name, so a plugin tool that acts like one is judged
      #   like one.
      attr_reader :writes
      alias writes? writes

      # @return [Boolean] a memory_write call that removes a memory (remove:
      #   true), for a rule's memory: remove
      attr_reader :memory_remove
      alias memory_remove? memory_remove

      # @return [Boolean] a memory_write call that writes a model overlay
      #   (current_model_only: true), for a rule's memory: overlay
      attr_reader :memory_overlay
      alias memory_overlay? memory_overlay

      # @return [Hash, nil] a memory_write call's entry and its scope,
      #   {name:, scope:}: which memory the ask is about, in words rather than
      #   as the file it names (#paths); nil for another tool or a call the
      #   tool would refuse
      attr_reader :memory

      # @param call [Hash] the parsed tool call
      # @param context [Context]
      # @param model_key [String, nil] for a memory_write model overlay, and
      #   a rule's models:
      # @param model_name [String, nil] the bare model name, for a rule's models:
      # @param registry [Tools::Registry, nil] the session's tools: a plugin
      #   tool's entry says what it acts on (its targets:)
      # @param surface [Tools::ToolSurface, nil] the turn's: the entry is
      #   looked up in it (.entry_of) and call_tool's targets name what it
      #   reaches (nil: the registry's entry; call_tool's then raises
      #   Tools::MissingSurface)
      def self.for(call, context, model_key: nil, model_name: nil, registry: nil, surface: nil)
        tool = call[:name].to_s
        base = context.cwd
        command = nil
        paths = []
        cwd = base
        args = nil
        acts_as = nil
        participant = nil
        label = nil
        writes = false
        env = {}
        case tool
        when *SHELL_TOOLS
          command = call[:content].to_s
          env = env_of(call[:env])
          given = call[:cwd].to_s.strip
          cwd = File.expand_path(given, base) unless given.empty?
        when "write", "edit"
          writes = true
          paths.concat(absolutes(call[:path], base))
        when "read"
          paths.concat(absolutes(call[:content], base))
        when "memory_write"
          writes = true
          paths << memory_path(call, model_key)
        else
          given = plugin_targets(call, registry, surface)
          command = given[:command]
          writes = given[:writes]
          given_cwd = given[:cwd].to_s.strip
          cwd = File.expand_path(given_cwd, base) unless given_cwd.empty?
          paths.concat(given[:paths].flat_map { |path| absolutes(path, cwd) })
          entry = entry_of(tool, registry, surface)
          args = given[:args] || call[:args] if entry && !entry.core? && call[:args].is_a?(Hash)
          acts_as = given[:acts_as]
          participant = participant_of(entry, acts_as, registry, surface)
          label = given[:label]
        end
        memory_remove = tool == "memory_write" && call[:remove].to_s.strip.downcase == "true"
        memory_overlay = tool == "memory_write" && !memory_remove && call[:current_model_only].to_s.strip.downcase == "true"
        memory = tool == "memory_write" ? memory_facts(call) : nil
        new(tool: tool, command: command, paths: paths.compact, cwd: cwd, env: env, repo_root: context.repo_root(cwd),
            repo: context.repo(cwd), args: args, acts_as: acts_as, label: label, writes: writes, participant: participant,
            memory_remove: memory_remove,
            memory_overlay: memory_overlay, memory: memory,
            model_name: model_name, model_key: model_key, session_root: context.repo_root(base) || base,
            chi_dirs: -> { chi_dirs(context, base) }, hooks_dirs: -> { context.hooks_dirs(base) })
      end

      # What a plugin tool's targets: callable says the call acts on:
      # {command:, paths:, writes:, cwd:, acts_as:, args:, label:}, each
      # optional; a callable
      # that raises or gives something else counts as nothing (and is
      # logged). args: counts when it is a Hash; acts_as: is dropped (and
      # logged) when it names a core tool or another bundle's tool, so a
      # call can't pass for one and match (or reuse the approvals of) its
      # rules. label: counts when it is one short line (.label_of). writes:
      # counts only for a literal true: the tool says its paths are written,
      # and the checks that guard write/edit judge them (.writes?). A
      # missing surface (Tools::MissingSurface) is raised, never taken as
      # nothing: call_tool's acts_as would go missing, and with it the
      # mcp_* rules on the call (fail-open).
      def self.plugin_targets(call, registry, surface = nil)
        entry = entry_of(call[:name], registry, surface)
        none = { command: nil, paths: [], writes: false, cwd: nil, acts_as: nil, args: nil, label: nil }
        return none unless entry && !entry.core? && entry.targets

        given = entry.targets_of(call, surface)
        return none unless given.is_a?(Hash)

        given = given.transform_keys(&:to_sym)
        command = given[:command].to_s
        { command: command.empty? ? nil : command, paths: Array(given[:paths]).map(&:to_s), writes: given[:writes] == true,
          cwd: given[:cwd],
          acts_as: acts_as_of(given[:acts_as], entry, registry, surface), args: given[:args].is_a?(Hash) ? given[:args] : nil,
          label: label_of(given[:label], entry) }
      rescue Tools::MissingSurface
        raise
      rescue StandardError => e
        Log.warn(:plugins, "plugin_targets_failed", tool: call[:name].to_s, error: e.class.name,
                                                    msg: "#{call[:name]} targets failed: #{e.message}")
        none
      end

      # +name+ as the acts_as of +entry+'s calls: nil for none, and for a
      # core tool or a tool another bundle registered (logged); the tool's
      # own name is no alias either. chi's tool index (call_tool, source
      # ToolIndex::SOURCE) skips the other-bundle check: its call_targets
      # only name a tool one of its sources published (or a source-prefixed
      # name, ToolIndex#claimed), so the registry is the wrong owner test,
      # and a bundle tool sharing an MCP tool's name would otherwise take
      # call_tool calls of that tool out of its mcp_* rules.
      def self.acts_as_of(name, entry, registry, surface = nil)
        name = name.to_s.strip
        return nil if name.empty? || name == entry.name

        other = entry_of(name, registry, surface)
        whose = if CORE_TOOLS.include?(name) || other&.core? then "a core tool"
                elsif other && other.source != entry.source && entry.source != Tools::ToolIndex::SOURCE
                  "bundle #{other.source}'s tool"
                end
        return name unless whose

        if first_drop?(registry || surface, entry.name, name)
          Log.warn(:plugins, "plugin_acts_as_dropped", tool: entry.name, acts_as: name,
                                                       msg: "#{entry.name} targets: acts_as #{name} dropped: it is #{whose}")
        end
        nil
      end

      # The tool +name+ names: the turn's entry (+surface+'s registered),
      # else +registry+'s (a gate without a turn's surface); nil for none.
      # @return [Tools::Registry::Entry, nil]
      def self.entry_of(name, registry, surface)
        name = name.to_s
        surface ? surface.registered[name] : registry&.[](name)
      end

      # A plugin tool's call's participant: (Registry::Entry#participant):
      # :deny when its entry or the tool its call acts as (call_tool's
      # acts_as: a call whose inner args didn't unwrap) is declared so; else
      # its entry's; nil for chi's own tools and a call with no entry.
      def self.participant_of(entry, acts_as, registry, surface)
        return nil unless entry && !entry.core?
        return :deny if acts_as && entry_of(acts_as, registry, surface)&.participant == :deny

        entry.participant
      end
      private_class_method :participant_of

      # The drops logged, per registry (a session's): each tool's acts_as
      # once, not at every call (targets run several times a call).
      DROPS_LOGGED = ObjectSpace::WeakKeyMap.new
      DROPS_LOCK = Mutex.new

      def self.first_drop?(registry, tool, acts_as)
        DROPS_LOCK.synchronize { !(DROPS_LOGGED[registry] ||= Set.new).add?([tool, acts_as]).nil? }
      end
      private_class_method :first_drop?

      # The longest label: the question takes from targets:.
      LABEL_CHARS = 80

      # +label+ as a call's question label: stripped; nil for none, and for
      # anything but a String of one line up to LABEL_CHARS (logged).
      def self.label_of(label, entry)
        return nil if label.nil?

        text = label.is_a?(String) ? label.strip : nil
        return nil if text && text.empty?
        return text if text && !text.include?("\n") && text.length <= LABEL_CHARS

        Log.warn(:plugins, "plugin_label_ignored", tool: entry.name,
                                                   msg: "#{entry.name} targets: label ignored: not one line of at most #{LABEL_CHARS} characters")
        nil
      end

      # chi's own dirs (ParentApprovals.chi_dirs) and the session repo's
      # git hooks dirs (ChiDirs.touches).
      def self.chi_dirs(context, base) = ChiDirs.touches(context, base)

      # A shell call's env: as the tool reads it (an object, or JSON text
      # for one): {} for none, and for one the tool would refuse (it then
      # runs nothing).
      def self.env_of(given)
        given = JSON.parse(given) if given.is_a?(String) && !given.strip.empty?
        return {} unless given.is_a?(Hash)

        given.to_h { |key, value| [key.to_s, value.to_s] }.freeze
      rescue JSON::ParserError
        {}
      end

      # Whether +env+ sets a SHELL_REDEFINING_ENV variable (or a git config
      # one: ShellGitDirs::CONFIG_ENV).
      def self.redefines_shell?(env)
        env.each_key.any? do |key|
          SHELL_REDEFINING_ENV.include?(key) || key.start_with?(SHELL_REDEFINING_PREFIX) ||
            key.match?(ShellGitDirs::CONFIG_ENV)
        end
      end

      # +path+ (a file tool's, as Tools::ToolPath has it) absolute against
      # +base+: its lexical path (File.expand_path), and the one the kernel
      # opens when a `..` in it climbs out of a symlinked dir's target
      # (PathResolve.expand) after it; [] for a blank path. Every check
      # reads all of #paths, so it judges both.
      def self.absolutes(path, base)
        path = Tools::ToolPath.normalize(path)
        return [] if path.empty?

        [File.expand_path(path, base), PathResolve.expand(path, base)].uniq
      end

      # The file memory_write would write; nil when the call is invalid.
      def self.memory_path(call, model_key)
        entry = call[:path].to_s.strip
        return nil if entry.empty? || call[:scope].to_s.strip.empty?

        dir = Tools::MemoryRead.memories_dir(Tools::MemoryRead.normalize_scope(call[:scope]))
        overlay = call[:current_model_only].to_s.strip.downcase == "true" && model_key
        File.expand_path(overlay ? "#{entry}.#{model_key}.md" : "#{entry}.md", dir)
      rescue StandardError
        nil
      end

      # The memory a memory_write call is about, in the words the ask needs:
      # the entry and its scope, not its file; nil for a call the tool would
      # refuse (no entry, no scope, a scope chi has no folder for).
      def self.memory_facts(call)
        entry = call[:path].to_s.strip
        scope = Tools::MemoryRead.normalize_scope(call[:scope])
        return nil if entry.empty? || scope.nil?

        { name: entry, scope: scope }
      rescue StandardError
        nil
      end

      # @param chi_dirs [#call, nil] → the dirs touches_chi? looks for
      # @param hooks_dirs [#call, nil] → the session repo's git hooks dirs (#git_hooks_dirs)
      # @param env [Hash{String=>String}] the call's env: (.env_of)
      def initialize(tool:, command:, paths:, cwd:, repo_root:, env: {}, repo: nil, args: nil, acts_as: nil,
                     label: nil, model_name: nil, model_key: nil, session_root: nil, chi_dirs: nil, hooks_dirs: nil,
                     memory_remove: false, memory_overlay: false, memory: nil, writes: false, participant: nil)
        @env = env
        @participant = participant
        @acts_as = acts_as
        @label = label
        @writes = writes
        @memory_remove = memory_remove
        @memory_overlay = memory_overlay
        @memory = memory
        @repo = repo
        @chi_dirs = chi_dirs
        @hooks_dirs = hooks_dirs
        @session_root = session_root || repo_root || cwd
        @args = args
        @model_name = model_name
        @model_key = model_key
        @tool = tool
        @command = command
        @paths = paths
        @cwd = cwd
        @repo_root = repo_root
      end

      def shell? = SHELL_TOOLS.include?(@tool) || !@command.nil?

      # The homes and environments a shell call's words may resolve
      # against, as [home, env] pairs: chi's own, and when the call's env:
      # sets anything, that env over chi's (its HOME for ~ and a bare cd).
      # A check that asks when any pair crosses only ever asks more for an
      # env: than without one. Not kept (chi's env holds secrets).
      def shell_envs
        own = [Dir.home, ENV]
        return [own] if @env.empty?

        home = @env["HOME"].to_s
        [own, [home.empty? ? Dir.home : home, ENV.to_h.merge(@env)]]
      end

      # Whether the call's env: sets a variable that changes what the
      # command's words run (.redefines_shell?): such a command is never
      # read-only, nor tmp-write-only.
      def redefines_shell?
        return @redefines_shell if defined?(@redefines_shell)

        @redefines_shell = self.class.redefines_shell?(@env)
      end

      # What a rule's command: reads: a shell command with the body of each
      # heredoc its command only reads as data left out (ShellLex.code_text).
      # Approvals, the approval question and hooks keep #command.
      def rule_command
        return @rule_command if defined?(@rule_command)

        @rule_command = if @command.nil? then nil
                        elsif shell? then ShellLex.code_text(@command)
                        else @command
                        end
      end

      # The repository's name: its main checkout's folder (the folder
      # holding the common .git dir; a bare repo's name less .git), else
      # the repo root's folder; nil outside a repo.
      def repo_name
        if @repo
          base = File.basename(@repo)
          base == ".git" ? File.basename(File.dirname(@repo)) : base.delete_suffix(".git")
        elsif @repo_root
          File.basename(@repo_root)
        end
      end

      # Whether the effective model is a small one (guardrails.small_models,
      # read when first asked: once per call's targets).
      def small_model?
        return @small_model if defined?(@small_model)

        @small_model = ModelSize.small?(@model_name, @model_key)
      end

      # Whether any path is outside the session's repo (Outside.outside?:
      # symlinks resolved; a memory's file and tmp dirs don't count).
      def outside_repo?
        @paths.any? { |p| Outside.outside?(p, root: @session_root) }
      end

      # The session repo's git hooks dirs (Context#hooks_dirs: core.hooksPath's
      # and the repo's own).
      def git_hooks_dirs
        @git_hooks_dirs ||= @hooks_dirs ? @hooks_dirs.call : []
      end

      # Whether any path is in a git hooks dir: one of #git_hooks_dirs, or any
      # .git/hooks folder (ShellPaths.git_hook?).
      def git_hook_path?
        @paths.any? { |path| ShellPaths.git_hook?(path, git_hooks_dirs) }
      end

      # The resolved forms used by rules' path: globs, once per target path.
      def real_forms(path)
        @real_forms ||= {}
        @real_forms[path] ||= PathResolve.reals(path)
      end

      # The resolved base used by rules' path: globs.
      def real_rule_base
        return @real_rule_base if defined?(@real_rule_base)

        @real_rule_base = PathResolve.real(@repo_root || @cwd)
      end

      # Where a shell call runs mutating git (ShellGitDirs: dirs, and
      # :unknown for one the text doesn't tell); [] for other tools.
      def git_dirs
        @git_dirs ||= if shell?
                        # The text's and the call's env: only. chi's own GIT_DIR and
                        # GIT_WORK_TREE aren't counted here, though execute inherits
                        # them and the command does act on that repo; GitInfo (the
                        # repo root and common dir this is compared with) follows them.
                        shell_envs.each_with_index.flat_map do |(home, vars), i|
                          ShellGitDirs.for(@command, cwd: @cwd, home: home, env: i.zero? ? {} : @env, vars: vars)
                        end.uniq
                      else
                        []
                      end
      end

      # Whether the command only reads (ReadOnlyShell); false without one.
      def read_only?
        return @read_only if defined?(@read_only)

        @read_only = !@command.nil? && !redefines_shell? && ReadOnlyShell.read_only?(@command)
      end

      # Whether the command only reads but for writes into a tmp dir that
      # +root+ isn't in (ReadOnlyShell.read_only_but_writes?,
      # Outside.tmp_write?): its > / >> targets, cp's destination and tee's
      # files, from the call's cwd and any cd before them. The child
      # boundary's; #read_only? stays what the rules read. Never for a call
      # whose env: redefines the shell (#redefines_shell?); the writes must
      # hold under each of #shell_envs.
      # @param root [String] the folder the writes must stay out of
      def read_only_but_tmp_writes?(root:)
        !@command.nil? && !redefines_shell? && shell_envs.all? do |home, env|
          ReadOnlyShell.read_only_but_writes?(@command, cwd: @cwd, home: home, env: env) do |path|
            Outside.tmp_write?(path, root: root)
          end
        end
      end

      # A memory file that reaches the system prompt: the identity memory and
      # the model notes (`model_notes_*`), with their overlays.
      PROMPT_MEMORY = /\A(?:identity(?:\..+)?|model_notes_.+)\.md\z/

      # Whether a path is a prompt-reaching memory file (.prompt_memory_path?),
      # for a rule's memory: prompt.
      def prompt_memory?
        return @prompt_memory if defined?(@prompt_memory)

        @prompt_memory = @paths.any? { |path| self.class.prompt_memory_path?(path) }
      end

      # Whether +path+, resolved (symlinks, .., the case the disk has),
      # lies right in a memories dir (the system scope or a project's) and
      # its name, in any case, is a PROMPT_MEMORY one: on a case-insensitive
      # disk MODEL_NOTES_x.md in Samagotchi/Memories is the same file chi
      # loads.
      def self.prompt_memory_path?(path)
        PathResolve.reals(path).any? do |real|
          next false unless File.basename(real).downcase.match?(PROMPT_MEMORY)

          dir = File.dirname(real)
          dir.casecmp?(PathResolve.real(MemoryPaths.system_dir)) ||
            File.dirname(dir).casecmp?(PathResolve.real(MemoryPaths.projects_dir))
        end
      rescue StandardError
        false
      end

      # Whether the command names a path in chi's own dirs (ShellPaths:
      # resolved paths, under any of #shell_envs; the text CHI_SHELL_TEXT
      # for a word that can't be resolved); false without a command.
      def touches_chi?
        return @touches_chi if defined?(@touches_chi)

        @touches_chi = !@command.nil? && begin
          require_relative "parent_approvals"
          dirs = @chi_dirs ? @chi_dirs.call : ParentApprovals.chi_dirs
          shell_envs.any? do |home, env|
            ShellPaths.touches?(@command, dirs: dirs, exact: ChiDirs.touches_exact, text: ParentApprovals::CHI_SHELL_TEXT, cwd: @cwd, home: home,
                                          env: env, tmp_roots: Outside.tmp_roots)
          end
        end
      end

      # Whether an rm -rf in the command reaches outside the tmp dirs
      # (RmTargets, under any of #shell_envs; a tmp dir the session's root
      # is in doesn't count as one).
      def rm_outside_tmp?
        return @rm_outside_tmp if defined?(@rm_outside_tmp)

        @rm_outside_tmp = !@command.nil? && shell_envs.any? do |home, env|
          RmTargets.outside_tmp?(@command, cwd: @cwd, tmp_roots: Outside.tmp_roots, session_root: @session_root,
                                           home: home, env: env)
        end
      end

      # Whether a shell call runs mutating git outside the session's repo
      # (an :unknown dir doesn't count).
      def git_outside_repo?
        git_dirs.any? { |dir| dir.is_a?(String) && Outside.outside?(dir, root: @session_root) }
      end

      # The hook event's targets: hash.
      def to_h
        { command: @command, paths: @paths, cwd: @cwd, repo_root: @repo_root, outside_repo: outside_repo?,
          git_dirs: git_dirs.map(&:to_s) }
      end
    end
  end
end
