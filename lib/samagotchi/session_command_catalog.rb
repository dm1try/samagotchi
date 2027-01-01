# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "turn_flow"
require_relative "continue_line"
require_relative "commands/registry"
require_relative "llm_context_command"
require_relative "thinking_command"
require_relative "toolkit_command"
require_relative "parent_answers_command"
require_relative "title_command"
require_relative "reasoning_history_command"
require_relative "working_set_command"
require_relative "recap_command"

module Samagotchi
  # The session commands' catalogue: their names, the registry of the
  # built-ins (SessionCommands' handlers, which #run instance_execs on a
  # SessionCommands, so the blocks name methods only the runner has) and
  # the class-level reads the UIs make of it (builtin_name, ui_only_entry,
  # delete_on_exit?…). No Engine, no tool: the attached TUI, chi web,
  # chi send and the prompt history require this file, not
  # session_commands (which loads tools/execute and tools/builtins for
  # !cmd and /context). Every caller of the class methods names this module
  # directly; SessionCommands only includes it, for its constants.
  module SessionCommandCatalog
    MODEL_COMMAND = "/model"
    MODELS_COMMAND = "/models"
    GUARDRAILS_COMMAND = "/guardrails"
    CONTEXT_COMMAND = "/context"
    HELP_COMMAND = "/help"
    LLM_CONTEXT_COMMAND = LLMContextCommand::NAME
    THINKING_COMMAND = ThinkingCommand::NAME
    TOOLKIT_COMMAND = ToolkitCommand::NAME
    PARENT_ANSWERS_COMMAND = ParentAnswersCommand::NAME
    # DriverCommand::NAME (a spec keeps them the same): the class loads
    # when the command runs (SessionCommands), not with the catalog (the
    # bundle test kit's load budget).
    DRIVER_COMMAND = "/driver"
    TITLE_COMMAND = TitleCommand::NAME
    # RunningCommand::NAME (a spec keeps them the same), as DRIVER_COMMAND.
    RUNNING_COMMAND = "/running"
    # ReloadCommand::NAME (a spec keeps them the same), as DRIVER_COMMAND.
    RELOAD_COMMAND = "/reload"
    # OnDemandCommand::NAME (a spec keeps them the same), as DRIVER_COMMAND.
    BUNDLE_COMMAND = "/bundle"
    REASONING_HISTORY_COMMAND = ReasoningHistoryCommand::NAME
    WORKING_SET_COMMAND = WorkingSetCommand::NAME
    # EditsCommand::NAME (a spec keeps them the same), as DRIVER_COMMAND:
    # the class loads when the command runs.
    EDITS_COMMAND = "/edits"
    # The /edits lines whose arguments are kept out of sight: apply's JSON
    # (the route's change, a typed line), in no event, echo, preview or log.
    EDITS_APPLY = %r{\A/edits\s+apply(?:\s|\z)}
    RECAP_COMMAND = RecapCommand::NAME
    # A literal: ObjectivesCommand loads on first use (SessionCommands autoloads it).
    OBJECTIVES_COMMAND = "/objectives"
    ROLLBACK_COMMAND = "!rollback"
    CONTINUE_COMMAND = TurnFlow::CONTINUE_COMMAND
    CALLBACK_COMMAND = "/callback"
    SHELL_BANG_PREFIX = "!"
    # /exit --delete: delete the session on the way out.
    EXIT_DELETE_FLAG = "--delete"

    # Puts the built-in commands into +registry+, in lookup order (!rollback
    # before !cmd): the ones #run runs, then the UIs' own (local: Tab and
    # help only).
    #
    # While a turn runs, a show form (the name alone) runs at once beside
    # it (it only reads); setting forms and !cmd run after the turn; !rollback
    # and /more are refused (Commands::Registry::MID_TURN).
    def self.register_builtins(registry)
      registry.register(ROLLBACK_COMMAND, "discard the interrupted turn and restore the pre-turn state",
                        id: :rollback) { |_text| rollback }
      registry.register("!", "run a shell command; its output goes into the conversation",
                        id: :shell, mid_turn: :queue, match: ->(text) { text.match?(/\A!\s*\S/) }) { |text| shell(text) }
      # #run passes who sent it (as_parent:) per call.
      registry.register(CONTINUE_COMMAND, "go on after the step limit (yes, no or no, <reason>)", id: :continue) { |text| continue_command(text) }
      # The UIs' own (the continue stops the worker), and, in no list, what
      # the worker answers a /continue that reached it. #run passes whether
      # an older chi sent it.
      registry.register(ContinueLine::NAME, "continue this session in a new one (/continue TASK: TASK is its first message)",
                        id: :continue_session, local: true, uis: %i[attached web])
      registry.register(ContinueLine::NAME, ContinueLine::NOT_HERE, id: :renamed_continue, fallback: ContinueLine::NOT_HERE) do |text|
        renamed_continue(text)
      end
      # It reads the hosts only (the registry is mutex-guarded): mid-turn too.
      registry.register(MODELS_COMMAND, "list the hosts' models (/models <text> filters)", anytime: true) do |text|
        reply(models_listing(text.delete_prefix(MODELS_COMMAND).strip))
      end
      registry.register(GUARDRAILS_COMMAND, "list guardrails, revoke an approval or flag a System 1 auto-allow",
                        mid_turn: show_mid_turn(GUARDRAILS_COMMAND)) do |text|
        guardrails(text.delete_prefix(GUARDRAILS_COMMAND).strip)
      end
      # The list only reads the store; attach and decline only write it (the
      # note waits for the next between-turn delivery): mid-turn too.
      registry.register(CONTEXT_COMMAND, "list the attached context and its candidates (chi context); attach NAME, " \
                                         "decline NAME: a candidate", anytime: true,
                                                                     match: ->(text) { text.match?(%r{\A/context(?:\s+.*)?\z}i) }) do |text|
        context_command(text.strip.sub(%r{\A/context}i, "").strip)
      end
      registry.register(MODEL_COMMAND, "show or switch the model", mid_turn: show_mid_turn(MODEL_COMMAND),
                        match: ->(text) { text.match?(%r{\A/model(?:\s+.*)?\z}) }) { |text| model(text) }
      # Setting it saves the session; it takes effect at the next turn's start.
      registry.register(LLM_CONTEXT_COMMAND, "show or set this session's LLM context strategy, apply rule, budget and cut",
                        id: :llm_context, mid_turn: show_mid_turn(LLM_CONTEXT_COMMAND), match: ->(text) { text.match?(%r{\A/llm-context(?:\s+.*)?\z}) }) { |text| llm_context(text) }
      registry.register(THINKING_COMMAND, "show or set this session's thinking level (#{Thinking::LEVELS.join("|")})",
                        id: :thinking, mid_turn: show_mid_turn(THINKING_COMMAND), match: ->(text) { text.match?(%r{\A/thinking(?:\s+.*)?\z}) }) { |text| thinking(text) }
      registry.register(REASONING_HISTORY_COMMAND, "show or set which of its reasoning this session's model gets back (drop|turn|all|default)",
                        id: :reasoning_history, mid_turn: show_mid_turn(REASONING_HISTORY_COMMAND),
                        match: ->(text) { text.match?(%r{\A/reasoning-history(?:\s+.*)?\z}) }) { |text| reasoning_history(text) }
      registry.register(TOOLKIT_COMMAND, "show or change the tools this session declares (NAME, add TOOL, remove TOOL)",
                        id: :toolkit, mid_turn: show_mid_turn(TOOLKIT_COMMAND),
                        match: ->(text) { text.match?(%r{\A/toolkit(?:\s+.*)?\z}) }) { |text| toolkit(text) }
      # The list reads only: mid-turn too; an op waits for the turn's end
      # (the next turn's first request is the first with it).
      registry.register(WORKING_SET_COMMAND, "list the working set; drop, undrop, pin or unpin an item (drop KEY…)",
                        id: :working_set, mid_turn: show_mid_turn(WORKING_SET_COMMAND),
                        match: ->(text) { text.match?(%r{\A/working-set(?:\s+.*)?\z}) }) { |text| working_set(text) }
      # The list (and one turn's) reads only: mid-turn too; a change waits
      # for the turn's end. A change is the user's only (#run's yours:).
      registry.register(EDITS_COMMAND, "list the edits of what the model is sent; restore ID…, drop REF… [NOTE]",
                        id: :edits, private_args: EDITS_APPLY, mid_turn: ->(text) { text.match?(%r{\A/edits(?:\s+turn(?:\s.*)?)?\z}) ? :anytime : :queue },
                        match: ->(text) { text.match?(%r{\A/edits(?:\s+.*)?\z}m) }) { |text| edits(text) }
      # Tighten-only from anyone; loosening is a user's at a UI (#run's user_ui:).
      registry.register(PARENT_ANSWERS_COMMAND, "show or set what a parent agent may answer here (hard|standard|soft|default; " \
                                                "never looser than config.yml's)",
                        id: :parent_answers, mid_turn: show_mid_turn(PARENT_ANSWERS_COMMAND),
                        match: ->(text) { text.match?(%r{\A/parent-answers(?:\s+.*)?\z}) }) { |text| parent_answers(text) }
      # Only a field: naming the driver doesn't wait for the turn. A user's
      # at a UI (#run's user_ui:).
      registry.register(DRIVER_COMMAND, "show or name the agent that drives this session (NAME|none)",
                        id: :driver, anytime: true, match: ->(text) { text.match?(%r{\A/driver(?:\s+.*)?\z}) }) { |text| driver(text) }
      # Asked while something runs: beside it. Stopping a task is the user's
      # own line's (#run's yours:).
      registry.register(RUNNING_COMMAND, "list what this session is running now (stop PID ends a task)",
                        id: :running, anytime: true, match: ->(text) { text.match?(%r{\A/running(?:\s+.*)?\z}) }) { |text| running(text) }
      # Switches a bundle's plugin on the worker loop with no turn running:
      # typed during a turn it runs at the turn's end (the turn ends on the
      # old version). A user's at a UI, and it may ask (#run's user_ui:,
      # confirm:).
      registry.register(RELOAD_COMMAND, "switch a bundle's plugin: NAME (as installed), --from PATH, --back, --to HASH; alone, list them", id: :reload, mid_turn: :queue) do |text|
        reload(text)
      end
      # Loads a bundle that is out of the session, as /reload does; alone,
      # it only lists them.
      registry.register(BUNDLE_COMMAND, "load a bundle that is out of this session (NAME); alone, list them",
                        id: :bundle, mid_turn: show_mid_turn(BUNDLE_COMMAND)) { |text| bundle(text) }
      # Only a name: renaming a running session doesn't wait for its turn.
      registry.register(TITLE_COMMAND, "show or set this session's title (--clear: back to its first message)",
                        id: :title, anytime: true, match: ->(text) { text.match?(%r{\A/title(?:\s+.*)?\z}) }) { |text| title(text) }
      # An edit only writes a note file (it goes in between turns): mid-turn too.
      registry.register(OBJECTIVES_COMMAND, "show or edit what this session is to achieve (set A | B, add TEXT, edit ID TEXT, done ID…, drop ID…, undo ID…, check ID, track)",
                        id: :objectives, anytime: true) { |text| objectives(text) }
      registry.register(HELP_COMMAND, "list the commands, the bundles' too", anytime: true) do |text|
        help_command(text.delete_prefix(HELP_COMMAND).strip)
      end
      # A sign-in's ending pasted from a browser elsewhere (ctx.sign_in): at
      # once, a turn running or not. Its address holds a one-time code: kept
      # out of every event, log and echo (private_args, QueuedCommand).
      # #run passes who sent it (as_parent:): a parent agent may not. Its
      # match takes any line after the word, more lines too (the handler
      # refuses those), so the address never goes to the model as a message.
      registry.register(CALLBACK_COMMAND, "finish a waiting sign-in with the address the browser ended on (/callback ADDRESS)",
                        anytime: true, private_args: true,
                        match: ->(text) { text.match?(%r{\A/callback(?:\s|\z)}) }) { |text| callback(text) }
      # The web shows the same text (GET /api/sessions/:id/stats, its text).
      registry.register("/stats", "show the session's stats", local: true, uis: %i[attached web])
      # /recap with words (on|off|default, or a slip: the usage) runs here:
      # it toggles the idle job only, so it doesn't wait for a running turn.
      # The bare /recap shows the recap: the UIs' own, under the same name
      # (Registry#register); /help lists the name once, with this entry's
      # description.
      registry.register(RECAP_COMMAND, "show the session's recap (in a terminal); on|off|default sets this session's own",
                        id: :recap_setting, anytime: true, match: ->(text) { text.match?(%r{\A/recap\s+\S}) }) { |text| recap_setting(text) }
      registry.register(RECAP_COMMAND, "show the session's recap", local: true, match: ->(text) { text == RECAP_COMMAND })
      # Bare `exit` too; any case; --delete after it.
      registry.register("/exit", "leave (--delete also deletes the session)", local: true,
                                                                              match: exit_match("/?exit"))
      registry.register("/quit", "leave, like /exit", id: :exit, local: true, match: exit_match("/quit"))
      registry.register("/archive", "leave and archive the session: hidden from the lists, kept for good", local: true,
                                                                                                          match: ->(text) { text.casecmp?("/archive") })
      # The terminal's: the web has no worker to leave running.
      registry.register("/detach", "leave and keep the worker running", local: true, uis: [:attached],
                                                                        match: ->(text) { text.casecmp?("/detach") })
      # /cut TEXT and /queue TEXT while a turn runs: a delivery the UIs parse
      # themselves (ComposerRoute.steer_choice) before any command check; the
      # entries exist for Tab completion and /help. The web composer sends
      # /cut too (its queue is Alt+Enter). The attached TUI queues in its
      # worker's input files.
      registry.register("/cut", "cut the running generation and go in now (/cut TEXT)",
                        local: true, uis: %i[attached web], match: ->(text) { text.casecmp?("/cut") || text.match?(%r{\A/cut\s+\S}) })
      registry.register("/queue", "run as the next turn after this one (/queue TEXT)",
                        local: true, uis: [:attached], match: ->(text) { text.casecmp?("/queue") || text.match?(%r{\A/queue\s+\S}) })
      # Takes back the newest message this attached TUI queued, before it
      # runs (the worker's POST turn/dequeue); the web has × on the bubble.
      registry.register("/unqueue", "remove your newest queued message before it runs", local: true, uis: [:attached],
                                                                                          match: ->(text) { text.casecmp?("/unqueue") })
      # The participants bundle's /share and /participants while it is
      # absent or older (Entry#fallback): private, in no list, they only
      # answer that it is needed, so a typed name or email never becomes a
      # model turn, and chi web knows the two names with no worker. The
      # bundle's own commands take their place.
      PARTICIPANTS_FALLBACKS.each do |name, description|
        # anytime, as a bundle's private command: it answers beside a turn too.
        registry.register(name, description, anytime: true, private_command: true, fallback: PARTICIPANTS_FALLBACK) do |_text|
          reply("#{name}: #{PARTICIPANTS_FALLBACK}", status: :error)
        end
      end
      registry
    end

    # The words of the bundles that are out of the session (/btw: SessionBundles#command_words)
    # answer how to load one, with text after them too, so none of it goes
    # to the model, and offer the load (.load_offer). A name the session has
    # a command for already is left.
    # Before the plugins load: a loaded bundle's command takes its place.
    # @param words [Hash{String => String}] command name => out bundle
    # @return [void]
    def self.register_out_bundles(registry, words)
      taken = registry.entries.map(&:name)
      words.each do |name, bundle|
        next if taken.include?(name)

        text = "the bundle #{bundle} is out of this session: #{BUNDLE_COMMAND} #{bundle} loads it"
        output = "#{name}: #{text}. #{NOTHING_SENT}"
        offer = load_offer(bundle, output)
        # private_args: the bundle's own command may keep its words out of sight.
        registry.register(name, text, anytime: true, private_args: true, fallback: text, out: bundle) { |_text| reply(output, status: :error, confirm: offer) }
      end
    end

    # What an out bundle's command says of the words typed after it: they
    # are kept nowhere, so the user types them again.
    NOTHING_SENT = "Nothing was sent."

    # The load an out bundle's command offers: the web's Load button and the
    # line in the terminal's input, both /bundle NAME as the user would type
    # it, so the load asks about the prompt cache itself. The page draws the
    # body in place of the output, so it says all of it.
    # @return [CacheConfirm::Confirm]
    def self.load_offer(bundle, output)
      line = "#{BUNDLE_COMMAND} #{bundle}"
      CacheConfirm::Confirm.new(line: line, text: output, title: "Load #{bundle}?", button: "Load",
                                body: "The bundle #{bundle} is out of this session: #{line} loads it, for the rest of the session. #{NOTHING_SENT}")
    end
    private_class_method :load_offer

    # The commands of a session with no worker, as Registry#listing gives
    # them: core's, and the words of the bundles that are out of it.
    # @param bundles [SessionBundles]
    # @return [Array<Hash>]
    def self.idle_listing(bundles)
      return builtin_registry.listing if bundles.none?

      register_builtins(Commands::Registry.new).tap { |registry| register_out_bundles(registry, bundles.command_words) }.listing
    end

    # What a participants fallback answers, and what its refusal says.
    PARTICIPANTS_FALLBACK = "needs the participants bundle of this chi: run chi update, then restart the session " \
                            "(or chi bundle install participants)"
    PARTICIPANTS_FALLBACKS = { "/share" => "invite someone into this session",
                               "/participants" => "list this session's participants" }.freeze

    # @return [#call] line → :anytime for +name+ alone (it shows), else
    #   :queue (it sets what the next turn runs under)
    def self.show_mid_turn(name)
      ->(text) { text == name ? :anytime : :queue }
    end
    private_class_method :show_mid_turn

    # @param word [String] the regexp source of the exit word
    def self.exit_match(word)
      pattern = /\A#{word}(?:\s+#{EXIT_DELETE_FLAG})?\z/i
      ->(text) { text.match?(pattern) }
    end
    private_class_method :exit_match

    # @return [Boolean] an exit line (/exit, /quit, exit) that deletes the session too
    def self.delete_on_exit?(line) = line.to_s.split.last.to_s.casecmp?(EXIT_DELETE_FLAG)

    # The built-ins alone, for callers without an Engine (an attached TUI
    # before its snapshot names the session's commands, specs).
    # @return [Commands::Registry] frozen
    def self.builtin_registry
      @builtin_registry ||= register_builtins(Commands::Registry.new).freeze
    end

    # The built-ins with words kept out of sight (private_args: /callback's
    # one-time code), for a page that can't match a line itself: by the whole
    # name, so all of /edits, though only its apply lines are.
    # @return [Array<String>] names, each once
    def self.private_names = builtin_registry.entries.select(&:private_args).map(&:name).uniq

    # The built-ins chi web's start page offers as a session's first line,
    # each with its words, which end in an example. The rule: with words after
    # it, it sets up the session or starts its work, and the start page has
    # no control for it (as it has for /model, /thinking, /toolkit).
    # @param out [Array<String>] the bundles a new session starts without
    #   (SessionBundles#out): /bundle only with one
    # @return [Hash{String => String}] name => words
    def self.start_commands(out = [])
      commands = { OBJECTIVES_COMMAND => "set this session's goals: #{OBJECTIVES_COMMAND} set fix the login | add a test",
                   TITLE_COMMAND => "name this session: #{TITLE_COMMAND} Login fixes" }
      return commands if out.empty?

      commands.merge(BUNDLE_COMMAND => "load a bundle new sessions start without: #{BUNDLE_COMMAND} #{out.first}")
    end

    # The names of the slash commands every session has, for a page with no
    # session (a fallback only answers for a bundle that is missing).
    # @return [Array<String>] each once, sorted
    def self.session_names = builtin_registry.entries.select { |entry| entry.slash? && !entry.fallback }.map(&:name).uniq.sort

    # The UI-only built-in command +text+ is a line of (/stats, /exit, …), or
    # nil: neither a worker nor a one-shot run (chi send, chi -p
    # --non-interactive) runs it, so they refuse it rather than send it to
    # the model as a prompt. What the UIs run: the line as the entry's match
    # takes it — bare "exit" too (/exit's match), but not with arguments
    # ("/exit --delete" is a UI line; "/stats please" is a prompt), as in a
    # terminal.
    # @return [Commands::Registry::Entry, nil]
    def self.ui_only_entry(text)
      line = text.to_s.strip
      return nil unless line.start_with?("/", "!") || line.match?(/\Aexit\z/i)

      entry = builtin_registry.lookup_local(line)
      return nil unless entry
      return entry if line == entry.name

      line.match?(/\Aexit\z/i) ? entry : nil
    end

    # Why a UI-only command isn't run by +runner+ ("chi send"): /stats points
    # at its model-free reader (naming the session +id+ when there is one),
    # which reads the session's machine: under chi --remote NAME (+remote+)
    # it runs there.
    # @return [String]
    def self.ui_only_refusal(name, id, runner:, remote: nil)
      return "#{name} is a terminal and web command; #{runner} doesn't run it" unless name == "/stats"

      "#{name} is a terminal and web command; use chi sessions stats #{id ? id[0, 8] : "ID"}#{" on #{remote}" if remote}"
    end

    # The name of this chi's own session command +line+ is (one a worker
    # runs), or nil. A worker that answers such a line unknown_command runs
    # an older chi that doesn't have it yet (/llm-context against 0.39.0):
    # the UIs say so (BridgeClient.stale_worker_message) instead of "not a
    # session command".
    # @return [String, nil]
    def self.builtin_name(line) = builtin_registry.lookup(line)&.name

    # How help and errors name an entry (the shell's "!" is "!<cmd>").
    def self.display_name(entry) = entry.name == SHELL_BANG_PREFIX ? "#{SHELL_BANG_PREFIX}<cmd>" : entry.name

    module Help
      # /help's note per listed mid_turn (the web's command list says the same).
      MID_TURN_NOTES = { "anytime" => "mid-turn too", "depends" => "show: mid-turn too" }.freeze

      # /help: every command in the registry, or one command's usage and fields.
      # The session's commands come first, then the bundles', then the UIs'
      # own (marked by UI), each group by name.
      # @return [String]
      def help_listing
        entries = help_entries
        width = entries.map { |entry| SessionCommandCatalog.display_name(entry).length }.max || 0
        "commands:\n#{entries.map { |entry| help_line(entry, width) }.join("\n")}"
      end

      # Where a UI's own entry runs, for /help: the attached TUI is
      # "terminal" (also for no uis: the terminal), then "web". An older
      # worker's :repl is no UI any more.
      # @param uis [Array<Symbol>, nil]
      # @return [String] "terminal", "web", "terminal and web"
      def ui_words(uis)
        return "terminal" if uis.nil?

        words = uis.include?(:attached) ? ["terminal"] : []
        words << "web" if uis.include?(:web)
        words.join(" and ")
      end

      private

      def help_command(text)
        return reply(help_listing) if text.strip.empty?

        name = text.strip
        name = "/#{name}" unless name.start_with?("/", "!")
        entries = help_entries
        entry = entries.find { |item| item.name.casecmp?(name) }
        entry ||= @registry.entries.find { |item| item.fallback && item.name.casecmp?(name) }
        return reply("/help: no command #{name}", status: :error) unless entry

        if entry.params
          reply([entry.params.usage(entry.name), *entry.params.field_lines].join("\n"))
        else
          width = [entries.map { |item| SessionCommandCatalog.display_name(item).length }.max || 0,
                   SessionCommandCatalog.display_name(entry).length].max
          reply(help_line(entry, width))
        end
      end

      # A name with a UI's entry and the session's (/recap) is listed once,
      # as the session's (registered first).
      def help_entries
        @registry.entries.reject(&:fallback).uniq(&:name).sort_by { |entry| [help_group(entry), entry.name] }
      end

      def help_line(entry, width)
        notes = []
        notes << entry.source unless entry.source == "core"
        notes << "fields: #{entry.params.names.join(", ")}" if entry.params
        if entry.private_command
          notes << "answers only where it was asked"
        elsif MID_TURN_NOTES[entry.mid_turn_label]
          notes << MID_TURN_NOTES[entry.mid_turn_label]
        end
        notes << "#{ui_words(entry.uis)} only" if entry.local
        line = "  #{SessionCommandCatalog.display_name(entry).ljust(width)}  #{entry.description}"
        notes.empty? ? line : "#{line}  (#{notes.join("; ")})"
      end

      def help_group(entry)
        return 2 if entry.local

        entry.source == "core" ? 0 : 1
      end
    end
  end
end
