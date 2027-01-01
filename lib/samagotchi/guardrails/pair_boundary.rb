# frozen_string_literal: true

require "json"
require_relative "review_paths"
require_relative "shell_paths"
require_relative "shell_lex"
require_relative "pair_command"
require_relative "parent_approvals"
require_relative "../speaker"

module Samagotchi
  module Guardrails
    # A participant's turn (GuardrailWiring::PAIR): it acts with the
    # session's tools under the owner's guardrails, and their asks go to the
    # owner (GuardrailWiring#request_approval). This check sits in the
    # participant boundary's seat (GuardrailWiring#checks), on in
    # every guardrails mode and with guardrails.enabled: false, active only
    # while the running turn's author is a participant. An accident guard
    # for a trusted team, not containment. It denies, never asks (the
    # owner's approval would let the participant's text reach what only the
    # owner should), on:
    #   - secrets: ReviewPaths' denylist (chi's state and config dirs, the
    #     web token, grants and every participants.json among them; home
    #     secret dirs and files: keys, shell startup files, histories,
    #     credential files; project secret files) on every file tool's path,
    #     read or written (read, write, edit, a plugin's targets: paths), and
    #     on what a command does (execute, and any call whose targets carry
    #     a command: PairCommand, which also refuses chi and chi web on a
    #     loopback name, URL openers (open, xdg-open, a browser) and
    #     listeners (nc -l, socat …LISTEN, a static HTTP server), background
    #     and scheduled jobs, the environment and
    #     credential printers, git config writes (reads only), home sweeps
    #     and links to them, and a program named by a $var or a glob); a
    #     write or edit of git's hooks (GIT_HOOKS);
    #   - owner-voiced tools (TOOL_CLASSES' :owner_voiced, and any delegate_*
    #     tool): what speaks or acts in the owner's name beyond this turn (a
    #     delegate, a reminder, a schedule, a note to another session, a
    #     background task, a forgotten output, the session's loaded tools, a
    #     move on the owner's objectives, a plugin switch); the tools that read the owner's
    #     background tasks (:owner_tasks); the readers of the owner's other
    #     sessions, reminders and schedules and of the session's attached
    #     context (:owner_reader: list_sessions, list_reminders,
    #     list_schedules, context_read); and memory_write: a memory reaches
    #     the owner's later sessions;
    #   - ask_user_question: there is no one on the participant's side to
    #     answer it here; the model asks in its reply instead;
    #   - a plugin tool its bundle gave a privilege, chi.tool(privilege:)
    #     (Targets#participant :deny: by name, and through call_tool, which
    #     ToolIndex#unwrap renames to it before the gate): before its path
    #     and command checks and before UNTARGETED's ask.
    # And it asks the owner, always (Verdict#fresh_ask: no stored approval
    # answers it, and the rules can't lower it), before a write or an edit
    # that may land outside the session's project root, or a command that
    # may write there (failing closed: PairCommand#outside_writes?); a tmp
    # dir the project isn't in aside (PairCommand.writable?). No project
    # (the home folder or above it): every write asks.
    # Everything else goes on to the owner's checks and rules as for the
    # owner's turns.
    class PairBoundary
      RULE = "pair-boundary"
      SOURCE = "core"
      # Every built-in tool (ToolNames::NAMES, spec/guardrails/pair_boundary_spec.rb
      # fails on one missing here) and find_tools (Tools::ToolIndex::FIND_NAME)
      # by what a participant's turn may do with it:
      #   :owner_voiced  denied (OWNER_ONLY): it speaks or acts in the owner's name beyond this turn
      #   :owner_tasks   denied (OWNER_TASKS): it reads the owner's background tasks (a pair turn
      #                  starts none: task_create is owner-voiced, and its execute is never handed over)
      #   :owner_reader  denied (OWNER_READS): it reads the owner's other sessions, reminders,
      #                  schedules or the session's attached context
      #   :memory_write  denied (MEMORY_WRITE)
      #   :ask           denied (ASK)
      #   :checked       goes on to the path and command checks below
      # A name not here (a plugin's or an MCP server's tool) goes on to them
      # too, but a delegate_* one (OWNER_VOICED_PREFIX), and a plugin tool
      # declaring a privilege (its entry's participant: :deny), refused as BUNDLE_OWNER. call_tool isn't
      # here: ToolIndex#unwrap renames call_tool(chi/list_sessions) to
      # list_sessions before the guardrails see it.
      TOOL_CLASSES = {
        "execute" => :checked, "read" => :checked, "write" => :checked, "edit" => :checked,
        "memory_read" => :checked, "web_fetch" => :checked,
        "memory_write" => :memory_write,
        "ask_user_question" => :ask,
        "task_wait" => :owner_tasks, "task_get" => :owner_tasks, "task_list" => :owner_tasks,
        "list_sessions" => :owner_reader, "list_projects" => :owner_reader, "project_memory" => :owner_reader,
        "list_reminders" => :owner_reader, "list_schedules" => :owner_reader, "context_read" => :owner_reader,
        "delegate" => :owner_voiced, "delegate_result" => :owner_voiced, "register_reminder" => :owner_voiced,
        "cancel_reminder" => :owner_voiced, "send_note" => :owner_voiced, "ask_session" => :owner_voiced, "forward" => :owner_voiced,
        "forget_outputs" => :owner_voiced, "task_create" => :owner_voiced, "task_stop" => :owner_voiced,
        "find_tools" => :owner_voiced, "objectives" => :owner_voiced, "schedule_task" => :owner_voiced,
        "cancel_schedule" => :owner_voiced, "plugin_reload" => :owner_voiced
      }.freeze
      OWNER_VOICED_PREFIX = "delegate_"
      WRITE_TOOLS = %w[write edit].freeze

      ADVICE = "This is a participant's turn: work with this session's other tools, and say in your reply what " \
               "only the owner can do."
      SECRET = "a participant's turn can't read or write secrets or chi's own files"
      OWNER_ONLY = "a participant's turn can't use %s: it acts in the owner's name beyond this turn"
      OWNER_TASKS = "a participant's turn can't use %s: the background tasks are the owner's, and their output with them"
      MEMORY_WRITE = "a participant's turn writes no memories: they reach the owner's later sessions; say in your " \
                     "reply what to remember"
      ASK = "a participant's turn can't ask the user: ask in your reply"
      OWNER_READS = "a participant's turn can't use %s: the owner's other sessions, reminders, schedules and " \
                    "attached context are the owner's to read"
      BUNDLE_OWNER = "a participant's turn can't use %s: its bundle keeps it for the owner"
      # A denied kind of TOOL_CLASSES (and :bundle_owner, a plugin tool
      # declaring a privilege) → its refusal (one with %s names the
      # tool).
      KIND_TEXTS = { owner_voiced: OWNER_ONLY, owner_tasks: OWNER_TASKS, owner_reader: OWNER_READS,
                     memory_write: MEMORY_WRITE, ask: ASK, bundle_owner: BUNDLE_OWNER }.freeze
      OUTSIDE_WRITE = "a participant's turn writes outside the session's project"
      NO_PROJECT = "a participant's turn writes, and this session's folder is the home folder or above it (or none): " \
                   "there is no project to keep it in"
      CHI = "a participant's turn can't run chi: its commands act in the owner's name (sessions, shares, answers)"
      BACKGROUND = "a participant's turn can't leave a command running in the background: it would outlive the turn"
      ENVIRONMENT = "a participant's turn can't read the environment or the keychain: they hold the owner's secrets"
      HOME_SWEEP = "a participant's turn can't search, copy or link a folder that holds secrets or chi's own files"
      LINK = "a participant's turn makes a link: a path through it can lead out of the project, so the owner " \
             "approves it"
      GIT_CONFIG = "a participant's turn writes no git config (git config but its reads, git -c, --config-env, a " \
                   "clone's or init's -c/--config, GIT_CONFIG_* and GIT_TEMPLATE_DIR): settings can make git run a " \
                   "command in the owner's name"
      ENV_LOADER = "a participant's turn runs mise or direnv: they load the project's env files (a mise.local.toml, " \
                   "an .envrc), which may hold the owner's secrets, so the owner approves it"
      MISE_CONFIG = "a participant's turn changes mise's config: the owner's next worker start runs it (its [env] " \
                    "can run commands), so the owner approves it"
      GIT_HOOKS = "a participant's turn can't write or install git's hooks (.git/hooks, .git/modules/*/hooks, core.hooksPath's folder, " \
                  "a template, pre-commit install, husky): git runs them in the owner's name"
      # chi web on loopback asks the owner's token too (Web::App#token_gate,
      # LAN mode); this text check stays as defense in depth: a loopback-only
      # chi web still answers loopback as the owner.
      CHI_WEB = "a participant's turn can't call chi web on this machine: it is the owner's (sessions, shares, answers)"
      # A page opened in the owner's browser carries the owner's cookies
      # (chi web's on 127.0.0.1 or the LAN address among them) to whatever
      # it points at; a port listening here could catch them.
      OPENER = "a participant's turn can't open a URL or a file in the owner's apps: a browser sends that page the " \
               "owner's cookies"
      LISTENER = "a participant's turn can't listen on a port: what it serves on this machine could catch the " \
                 "owner's browser cookies"
      NET = "a participant's turn runs a command chi can't read for sure (git or chi behind a program it doesn't " \
            "know, or a $(…) kept in a value the shell expands later), so the owner approves it"
      VERB = "a participant's turn runs only a program named plainly: no $, $(…) or glob in a command's name"
      # A plugin or MCP tool whose targets: name no command or path (a
      # browser MCP's navigate, say): nothing here can tell what it reaches.
      UNTARGETED = "a participant's turn calls a plugin tool chi can't see the targets of (no command or path), " \
                   "so the owner approves it"
      UNREADABLE = "a participant's turn runs only commands chi can read: split this command, or write the file " \
                   "with the write tool"
      UNREADABLE_ARGS = "a participant's turn calls a tool only with arguments chi can read (a JSON object)"
      # A pair turn's execute runs without the environment variables whose
      # names say they hold a secret (Tools::Builtins, PairBoundary.scrubbed_env).
      SECRET_ENV_NAME = /KEY|TOKEN|SECRET|PASS|CREDENTIAL|AUTH/i
      # chi web's port when config names none (Config's web.port default).
      DEFAULT_WEB_PORT = 4567

      # The ports chi web may answer on here: the one the running chi web
      # recorded (Web::Running), config's web.port, and the default. A
      # Bridge's port needs no entry: it answers only with its secret, in
      # the worker's bridge.json under chi's state dir (denied).
      # @return [Array<Integer>]
      def self.web_ports
        require_relative "../config"
        require_relative "../web/running"
        configured = Config.get("web.port").to_s.to_i
        [Web::Running.port, (configured if configured.positive?), DEFAULT_WEB_PORT].compact.uniq
      rescue StandardError, LoadError
        [DEFAULT_WEB_PORT]
      end

      # The unsets a pair turn's execute adds to its environment: every
      # variable of +env+ whose name SECRET_ENV_NAME matches.
      # @return [Hash{String => nil}]
      def self.scrubbed_env(env = ENV) = env.keys.grep(SECRET_ENV_NAME).to_h { |name| [name, nil] }

      # What a command word that can't be resolved to a path is matched
      # with: chi's own dirs (ParentApprovals::CHI_TEXT, the state dir,
      # the web's grants and token), the home secret dirs, and the secret
      # file names ReviewPaths::SECRET_FILE has.
      SECRET_TEXT = Regexp.union(
        ParentApprovals::CHI_TEXT,
        %r{\.local/state/samagotchi|web-grants|grants\.json|web-token},
        %r{(?:\A|[\s/'"=])\.(?:ssh|gnupg|aws|kube|docker)(?![\w.-])},
        %r{(?:\A|[\s/'"=])(?:\.env(?:\.[\w.-]*)?|\.envrc|#{MisePaths::LOCAL_FILE}|#{MisePaths::LOCAL_DIR_FILE}|[._]netrc|\.npmrc|\.pypirc|
           \.git-credentials)(?![\w-])}x,
        /\bid_(?:rsa|dsa|ecdsa|ed25519)\b|credentials|\.(?:pem|p12|pfx|tfstate)\b/
      )

      # @param author [#call] → String, nil: the running turn's author
      #   (the call's TurnContext#author, GuardrailWiring#pair_boundary);
      #   the check is off unless it is a
      #   participant's (Speaker.participant_author?)
      # @param denied_dirs [#call] → Array<String>: chi's own dirs
      # @param home [#call] → String, nil
      # @param root [#call] → String, nil: the session's project root (the
      #   work tree top of its folder); a write outside it asks the owner
      #   (none, or the home folder or above it: every write asks)
      # @param web_ports [#call] → Array<Integer>: chi web's ports here
      #   (.web_ports); a command naming one on a loopback name is denied
      def initialize(author:, root: -> {}, denied_dirs: -> { ReviewPaths.chi_dirs }, home: -> { Dir.home },
                     web_ports: -> { PairBoundary.web_ports })
        @web_ports = web_ports
        @author = author
        @root = root
        @denied_dirs = denied_dirs
        @home = home
      end

      # Vote on +verdict+ (its call and targets).
      def check(verdict)
        return verdict unless Speaker.participant_author?(@author.call)

        if (reason = refusal(verdict))
          return verdict.deny!(reason, rule: RULE, source: SOURCE, decided_by: "core", advice: ADVICE)
        end

        if (reason = ask_reason(verdict))
          verdict.ask!(reason, scopes: %w[once], rule: RULE, source: SOURCE, decided_by: "core")
          verdict.fresh_ask = true
        end
        verdict
      end

      private

      def refusal(verdict)
        call = verdict.call || {}
        tool = call[:name].to_s
        kind = TOOL_CLASSES.fetch(tool) { :owner_voiced if tool.start_with?(OWNER_VOICED_PREFIX) }
        kind ||= :bundle_owner if verdict.targets&.participant == :deny
        if (text = KIND_TEXTS[kind])
          return text.include?("%s") ? format(text, tool) : text
        end

        targets = verdict.targets
        if tool == "call_tool" && (built_in = call_tool_builtin_name(call)) && unreadable_call_tool_args?(call)
          if (text = KIND_TEXTS[TOOL_CLASSES.fetch(built_in)])
            return text.include?("%s") ? format(text, built_in) : text
          end

          return UNREADABLE_ARGS
        end
        return nil unless targets

        paths = denylist
        return SECRET if paths.secret_refusal(targets.paths.compact)
        return GIT_HOOKS if WRITE_TOOLS.include?(tool) && targets.git_hook_path?
        return command(targets, paths).refusal if targets.command

        nil
      end

      def call_tool_builtin_name(call)
        # both-keys: a tool's args, the model's JSON has strings and chi's own calls symbols
        name = call[:args].is_a?(Hash) ? call[:args]["tool"] || call[:args][:tool] : nil
        name = name.to_s.strip
        return unless name.start_with?("chi/")

        name = name.delete_prefix("chi/")
        name if TOOL_CLASSES.key?(name)
      end

      def unreadable_call_tool_args?(call)
        args = call[:args]
        return false unless args.is_a?(Hash)

        # both-keys: a tool's args, the model's JSON has strings and chi's own calls symbols
        inner = args["args"] || args[:args]
        return false if inner.nil? || (inner.is_a?(String) && inner.strip.empty?) || inner.is_a?(Hash)
        return true unless inner.is_a?(String)

        !JSON.parse(inner).is_a?(Hash)
      rescue JSON::ParserError
        true
      end

      # Why the owner is asked (fresh, once): a command that makes a link
      # (LINK), one that runs mise or direnv (ENV_LOADER), a write to mise's
      # config (MISE_CONFIG), a command chi can't read for sure (NET:
      # PairCommand#net_ask?), a write that may land outside the project (OUTSIDE_WRITE, or
      # NO_PROJECT without one), a plugin tool's call that names no command
      # or path (UNTARGETED: Targets#args is set for plugin tools only); nil
      # when nothing asks.
      def ask_reason(verdict)
        targets = verdict.targets
        return UNTARGETED if targets&.args && !targets.command && targets.paths.compact.empty?
        return LINK if targets&.command && command(targets, nil).links?
        return ENV_LOADER if targets&.command && command(targets, nil).loads_env?
        return MISE_CONFIG if mise_config_write?(verdict)
        return NET if targets&.command && command(targets, nil).net_ask?
        return nil unless outside_write?(verdict)

        project_root ? OUTSIDE_WRITE : NO_PROJECT
      end

      # A write or edit of a mise config file (MisePaths.config?), or a
      # command that writes or names one (PairCommand#mise_config_write?).
      def mise_config_write?(verdict)
        targets = verdict.targets
        return false unless targets
        return command(targets, nil).mise_config_write? if targets.command
        return false unless WRITE_TOOLS.include?(verdict.call&.dig(:name).to_s)

        targets.paths.to_a.compact.any? { |path| MisePaths.config?(File.expand_path(path, targets.cwd || Dir.pwd)) }
      end

      # A write or edit whose path may land outside the project root, or a
      # command that may write there (PairCommand#outside_writes?); a tmp
      # dir the project isn't in aside (PairCommand.writable?).
      def outside_write?(verdict)
        targets = verdict.targets
        return false unless targets
        return command(targets, nil).outside_writes? if targets.command
        return false unless WRITE_TOOLS.include?(verdict.call&.dig(:name).to_s)

        targets.paths.to_a.compact.any? do |path|
          !PairCommand.writable?(File.expand_path(path), root: project_root, cwd: targets.cwd)
        end
      end

      def command(targets, paths)
        @command = nil unless @command&.first == targets
        @command ||= [targets, PairCommand.new(targets.command, cwd: targets.cwd, home: home, root: project_root,
                                                                paths: paths || denylist, web: web_text, hooks_dirs: targets.git_hooks_dirs)]
        @command.last
      end

      # The session's project root; nil without one, or when it is the home
      # folder or above it (ReviewPaths.home_root?): then every write asks.
      def project_root
        root = @root.call.to_s
        root.empty? || ReviewPaths.home_root?(root, home) ? nil : root
      end

      def web_text = PairCommand.web_text(@web_ports.call, hostnames: PairCommand.hostnames)

      def denylist = ReviewPaths.new(root: nil, denied_dirs: @denied_dirs.call, home: @home.call)

      def home = @home.call.to_s
    end
  end
end
