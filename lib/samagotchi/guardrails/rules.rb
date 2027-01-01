# frozen_string_literal: true

require_relative "verdict"
require_relative "targets"
require_relative "model_size"
require_relative "../model_match"

module Samagotchi
  module Guardrails
    # Declarative rules from config.yml's `guardrails:` section (and, later,
    # installed bundles). All the fields a rule gives must match:
    #   tool:    a tool name, a list, or "shell" (a shell call, including a
    #            plugin tool whose targets: declare a command); a name may be
    #            a glob ("mcp_*", "mcp_{git,gh}_*"); it matches the call's
    #            name or the tool a plugin tool's call acts as (Targets#acts_as)
    #   command: a Ruby regex on a shell tool's command, the body of a
    #            heredoc its command only reads as data left out
    #            (Targets#rule_command, ShellLex.code_text)
    #   path:    "outside_repo", or a glob on the paths (absolute or "**/…"
    #            globs match the absolute path; others the path relative
    #            to the repo root, the cwd outside one): as typed
    #            (Targets#paths) and, for an ask or deny, as they resolve
    #            (PathResolve.reals, relative to the root as it resolves),
    #            so a symlink into .git/hooks doesn't slip past a hooks rule;
    #            or "git_hooks": the session repo's git hooks dirs
    #            (core.hooksPath's and its own) and any .git/hooks
    #            (Targets#git_hook_path?)
    #   git:     "outside_repo": a shell call runs a mutating git
    #            subcommand outside the session's repo (ShellGitDirs)
    #   models:  "small" (Guardrails::ModelSize, guardrails.small_models),
    #            or a glob on the bare model name or the model key, or a
    #            list of them ("|"-separated or a YAML list; ModelMatch):
    #            the rule only votes for a model that matches (no model
    #            matches none; missing = every model)
    #   touches: "chi_dirs": a command names a path in chi's config, hooks,
    #            approvals or bundles dir or a git hooks dir (resolved;
    #            a word that can't be resolved falls back to text)
    #   rm:      "outside_tmp": an rm -rf in a shell command reaches
    #            outside the tmp dirs (RmTargets)
    #   modes:   "strict", "auto" or a list of them: the rule only votes
    #            in those guardrails.mode values (missing = every mode;
    #            a rule from config.yml without it votes in every mode)
    #   memory:  "remove": a memory_write call with remove: true;
    #            "overlay": one that writes a model overlay
    #            (current_model_only: true); "prompt": a memory_write,
    #            write or edit of a memory file that reaches the system
    #            prompt (identity, model notes, their overlays;
    #            Targets#prompt_memory?)
    #   skip_read_only: true: a shell command that only reads
    #            (ReadOnlyShell) doesn't match
    # verdict ask|deny, reason, scopes (for an ask; default all).
    # `guardrails.disable` switches single rules off (#parse_disable).
    # A rule that doesn't parse raises ParseError: the Engine then denies
    # every call (a rule set that silently vanished is what this guards
    # against). Unknown keys are errors for the same reason (a typo).
    class Rules
      class ParseError < StandardError; end

      KEYS = %w[id tool command path git touches rm memory models modes skip_read_only verdict reason scopes].freeze
      MATCH_KEYS = %w[tool command path git touches rm memory].freeze
      VERDICTS = %w[ask deny].freeze
      # guardrails.mode's values.
      MODES = %w[auto strict].freeze
      GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB

      Rule = Struct.new(:id, :tools, :shell, :command, :path, :git, :touches, :rm, :memory, :models, :modes, :skip_read_only, :verdict, :reason,
                        :scopes, :source, keyword_init: true) do
        def matches?(targets)
          return false unless targets
          return false unless for_model?(targets.model_name, targets.model_key, -> { targets.small_model? })
          return false if tools && !tool_matches?(targets.tool) && !(targets.acts_as && tool_matches?(targets.acts_as)) &&
                          !(shell && targets.shell?)
          return false if command && !(targets.rule_command && command.match?(targets.rule_command))
          return false if path && !path_matches?(targets)
          return false if git && !targets.git_outside_repo?
          return false if touches && !targets.touches_chi?
          return false if rm && !targets.rm_outside_tmp?
          return false if memory && !memory_matches?(targets)
          return false if skip_read_only && targets.read_only?

          true
        end

        def memory_matches?(targets)
          case memory
          when "overlay" then targets.memory_overlay?
          when "prompt" then targets.prompt_memory?
          else targets.memory_remove?
          end
        end

        # Whether the rule votes in guardrails.mode +mode+.
        def for_mode?(mode) = modes.nil? || modes.include?(mode.to_s)

        def tool_matches?(name)
          tools.any? { |tool| Rules.glob?(tool) ? File.fnmatch(tool, name.to_s, File::FNM_EXTGLOB) : tool == name }
        end

        # Whether the rule votes for this model (its models:; without one,
        # for every model). +small+ says whether the model is a small one.
        def for_model?(name, key, small = -> { ModelSize.small?(name, key) })
          return true unless models

          ModelMatch.match?(models, name: name, key: key, small: small)
        end

        def path_matches?(targets)
          return targets.outside_repo? if path == "outside_repo"
          return targets.git_hook_path? if path == "git_hooks"

          base = targets.repo_root || targets.cwd
          glob = path.start_with?("~") ? File.expand_path(path) : path
          absolute = glob.start_with?("/", "**")
          real_base = nil
          targets.paths.any? do |p|
            forms = [[p, base]]
            # A resolved match only adds an ask or a deny; were a verdict
            # ever to let a call through, a symlink into its glob must not.
            if resolved_match?
              real_base ||= targets.real_rule_base
              forms += targets.real_forms(p).map { |real| [real, real_base] }
            end
            forms.any? do |form, from|
              candidate = absolute ? form : relative(form, from)
              candidate && File.fnmatch(glob, candidate, GLOB_FLAGS)
            end
          end
        end

        # Whether a path: glob also matches the paths as they resolve: for
        # an ask or a deny only.
        def resolved_match? = VERDICTS.include?(verdict.to_s)

        def relative(path, base)
          prefix = File.join(base, "")
          path.start_with?(prefix) ? path.delete_prefix(prefix) : nil
        end
      end

      # @param list [Array<Hash>, nil] the YAML rules
      # @param source [String] "config", "bundle <name>"
      # @return [Array<Rule>]
      def self.parse(list, source:)
        return [] if list.nil?
        raise ParseError, "rules must be a list" unless list.is_a?(Array)

        list.each_with_index.map { |raw, idx| parse_rule(raw, idx, source) }
      end

      def self.parse_rule(raw, idx, source)
        raise ParseError, "rule #{idx + 1} is not a mapping" unless raw.is_a?(Hash)

        raw = raw.transform_keys(&:to_s)
        id = raw["id"].to_s.strip
        label = id.empty? ? "rule #{idx + 1}" : "rule #{id}"
        unknown = raw.keys - KEYS
        raise ParseError, "#{label}: unknown key(s) #{unknown.join(", ")}" unless unknown.empty?
        raise ParseError, "#{label}: id is required" if id.empty?

        verdict = raw["verdict"].to_s
        raise ParseError, "#{label}: verdict must be ask or deny (got #{verdict.inspect})" unless VERDICTS.include?(verdict)
        unless MATCH_KEYS.any? { |k| raw.key?(k) }
          raise ParseError, "#{label}: give at least one of #{MATCH_KEYS.join(", ")}"
        end

        tools, shell = tools_of(raw["tool"], label)
        Rule.new(id: id, tools: tools, shell: shell, command: regex_of(raw["command"], label),
                 path: path_of(raw["path"], label), git: git_of(raw["git"], label),
                 touches: touches_of(raw["touches"], label), rm: rm_of(raw["rm"], label), memory: memory_of(raw["memory"], label),
                 models: models_of(raw["models"], label),
                 modes: modes_of(raw["modes"], label),
                 skip_read_only: flag_of(raw, "skip_read_only", label), verdict: verdict.to_sym,
                 reason: (raw["reason"] || "rule #{id}").to_s, scopes: scopes_of(raw["scopes"], label), source: source)
      end

      def self.tools_of(value, label)
        return [nil, false] if value.nil?

        names = Array(value).map(&:to_s)
        raise ParseError, "#{label}: tool must be a name or a list of names" if names.empty? || names.any?(&:empty?)

        [names.flat_map { |n| n == "shell" ? Targets::SHELL_TOOLS : [n] }.uniq, names.include?("shell")]
      end

      # Whether a rule's tool name is a glob.
      def self.glob?(name) = name.match?(/[*?\[{]/)

      def self.regex_of(value, label)
        return nil if value.nil?

        Regexp.new(value.to_s)
      rescue RegexpError => e
        raise ParseError, "#{label}: command is not a valid regex: #{e.message}"
      end

      def self.path_of(value, label)
        return nil if value.nil?
        raise ParseError, "#{label}: path must be a string" unless value.is_a?(String) && !value.empty?

        value
      end

      # Only "outside_repo" for now (room for globs later).
      def self.git_of(value, label)
        return nil if value.nil?
        raise ParseError, "#{label}: git must be outside_repo" unless value == "outside_repo"

        value
      end

      # Only "chi_dirs" for now.
      def self.touches_of(value, label)
        return nil if value.nil?
        raise ParseError, "#{label}: touches must be chi_dirs" unless value == "chi_dirs"

        value
      end

      # Only "outside_tmp" for now.
      def self.rm_of(value, label)
        return nil if value.nil?
        raise ParseError, "#{label}: rm must be outside_tmp" unless value == "outside_tmp"

        value
      end

      MEMORY_KINDS = %w[remove overlay prompt].freeze

      def self.memory_of(value, label)
        return nil if value.nil?
        raise ParseError, "#{label}: memory must be remove, overlay or prompt" unless MEMORY_KINDS.include?(value)

        value
      end

      def self.modes_of(value, label)
        return nil if value.nil?

        names = Array(value)
        unless !names.empty? && names.all? { |n| MODES.include?(n) }
          raise ParseError, "#{label}: modes must be #{MODES.join(" or ")}, or a list of them"
        end

        names
      end

      # A true/false key; missing is false.
      def self.flag_of(raw, key, label)
        value = raw.fetch(key, false)
        raise ParseError, "#{label}: #{key} must be true or false" unless [true, false].include?(value)

        value
      end

      # ModelMatch's grammar: a string ("|"-separated) or a list of names.
      def self.models_of(value, label)
        return nil if value.nil?

        names = Array(value)
        unless !names.empty? && names.all? { |n| n.is_a?(String) && !n.strip.empty? } && !ModelMatch.parse(value).empty?
          raise ParseError, "#{label}: models must be small, a glob or a list of them"
        end

        ModelMatch.parse(value)
      end

      def self.scopes_of(value, label)
        return nil if value.nil?

        scopes = Array(value).map(&:to_s)
        bad = scopes - Verdict::SCOPES
        raise ParseError, "#{label}: unknown scope(s) #{bad.join(", ")}" unless bad.empty?

        scopes
      end

      # config.yml's `guardrails.disable`: rule ids ("git-rebase", any
      # source) or "<bundle>:<id>" (that bundle's rule only).
      # @return [Array<String>]
      def self.parse_disable(value)
        return [] if value.nil?

        ids = Array(value)
        unless ids.all? { |id| id.is_a?(String) && !id.strip.empty? }
          raise ParseError, "disable must be a list of rule ids (id or bundle:id)"
        end

        ids.map(&:strip)
      end

      attr_reader :rules

      # @param rules [Array<Rule>] in order: config first, then bundles by name
      # @param enabled [Boolean] false: no rules, and hooks' asks are dropped
      # @param disable [Array<String>] from #parse_disable: rules that don't vote
      # @param mode [String] guardrails.mode: a rule whose modes: leave it
      #   out doesn't vote
      def initialize(rules = [], enabled: true, disable: [], mode: "auto")
        @rules = rules
        @enabled = enabled
        @disable = disable
        @mode = mode.to_s
      end

      def enabled? = @enabled

      # @return [String] guardrails.mode, "auto" or "strict"
      attr_reader :mode

      def disabled?(rule)
        @disable.any? { |entry| disables?(entry, rule) }
      end

      # The disable entries no loaded rule has (a typo, or an uninstalled bundle).
      def unmatched_disables
        @disable.reject { |entry| @rules.any? { |rule| disables?(entry, rule) } }
      end

      # A core check: every matching rule votes (strictest wins). A second
      # rule id that asks takes rule grants out (Verdict#second_rule_asks!);
      # asks from before the rules (the child boundary's) stay as they are.
      def check(verdict)
        return verdict unless @enabled

        asking = nil
        @rules.each do |rule|
          next if disabled?(rule)
          next unless rule.for_mode?(@mode)
          next unless rule.matches?(verdict.targets)

          if rule.verdict == :deny
            verdict.deny!(rule.reason, rule: rule.id, source: rule.source, decided_by: "rule")
          else
            verdict.note_ask_rule(rule.id)
            verdict.ask!(rule.reason, scopes: rule.scopes, rule: rule.id, source: rule.source, decided_by: "rule")
            verdict.second_rule_asks!(rule.scopes) if asking && asking != rule.id
            asking ||= rule.id
          end
        end
        verdict
      end

      def disables?(entry, rule)
        bundle, id = entry.include?(":") ? entry.split(":", 2) : [nil, entry]
        id == rule.id && (bundle.nil? || rule.source == "bundle #{bundle}")
      end
      private :disables?

      # A core check that runs right after the hooks: with guardrails
      # disabled, a hook's ask is dropped (a deny still applies).
      def hook_asks
        rules = self
        Object.new.tap do |check|
          check.define_singleton_method(:check) do |verdict|
            verdict.drop_ask! if !rules.enabled? && verdict.ask? && verdict.decided_by == "hook"
            verdict
          end
        end
      end
    end
  end
end
