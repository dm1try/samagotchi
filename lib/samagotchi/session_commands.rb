# frozen_string_literal: true

require_relative "config"
require_relative "degrade"
require_relative "model_profile"
require_relative "served_model"
require_relative "prompt_note"
require_relative "turn_flow"
require_relative "cache_confirm"
require_relative "user_typed"
require_relative "tools/execute"
require_relative "tools/builtins"
require_relative "context_candidate_choice"
require_relative "context_candidates"
require_relative "tools/context_read"
require_relative "tools/peers"
require_relative "commands/registry"
require_relative "session_command_catalog"
require_relative "llm_context_command"
require_relative "thinking_command"
require_relative "toolkit_command"
require_relative "parent_answers_command"
require_relative "title_command"
require_relative "reasoning_history_command"
require_relative "working_set_command"
require_relative "recap_command"
require_relative "guardrails/parent_policy"
require_relative "system_one/log"
require_relative "system_one/approval_label"
require_relative "system_one/record"

module Samagotchi
  # Loaded on first use (a /objectives line): keeps the bundle test kit's
  # load budget (spec/samagotchi/testing/sandbox_spec.rb).
  autoload :ObjectivesCommand, File.expand_path("objectives_command", __dir__)
  autoload :DriverCommand, File.expand_path("driver_command", __dir__)
  autoload :ReloadCommand, File.expand_path("reload_command", __dir__)
  autoload :EditsCommand, File.expand_path("edits_command", __dir__)

  # The session commands a session worker runs (a -p one-shot too): /model,
  # /models, /llm-context, /guardrails, /context, !rollback, !cmd and the answer to a continue offer. They act on
  # the Engine and its TurnFlow; the host prints the result's output and
  # runs a continue turn when asked to (#run never runs a turn).
  #
  # /stats, /recap, /exit, /quit, /archive and /detach are the terminal
  # UIs' own: they are in the registry (local:) for Tab and help, and so
  # both TUIs read the same words (Registry#lookup_local gives the entry,
  # its id says what to do), but #run never runs them.
  class SessionCommands
    include SessionCommandCatalog
    include SessionCommandCatalog::Help

    # A remote catalog has hundreds of ids (OpenRouter ~380): plain /models
    # shows this many per host; /models <text> lists every match.
    MODELS_PER_HOST = 20
    ALIAS_USAGE = "usage /model <model> --alias <name> [--default]"

    # Commands that may ask before a change that restarts the prompt cache
    # (CacheConfirm): #run passes them its confirm flag.
    CONFIRMING = %i[model llm_context thinking reasoning_history toolkit].freeze

    # @!attribute status [Symbol] :ok, or :error when the line was refused
    # @!attribute output [String, nil] what to tell the user
    # @!attribute changed [Array<Symbol>] :messages and/or :model
    # @!attribute model_name [String] the Engine's model after the command
    # @!attribute resume [Boolean] the host must now run the continue turn
    # @!attribute shell [Boolean] output is a !cmd's own output
    # @!attribute decision [Symbol, nil] an answer to the continue offer:
    #   :resume, :abort, :abort_with_reason or :invalid
    # @!attribute field [String, nil] the field an error is about (a
    #   params: check, Plugin::CommandError)
    # @!attribute confirm [CacheConfirm::Confirm, nil] a costly change asks
    #   first (nothing changed): the line that applies it
    # @!attribute reply [Plugin::Reply, nil] a private command's ctx.reply:
    #   only the asker's held answer carries it (Reply#to_wire)
    Result = Struct.new(:status, :output, :changed, :model_name, :resume, :shell, :decision, :confirm, :field, :reply,
                        keyword_init: true)

    # @return [String, nil] the model /model clear goes back to; nil when none
    attr_reader :default_model

    # @param default_model [String, nil] the config default, which /model clear
    #   restores and /model names (the Engine may have started elsewhere, e.g.
    #   on a resumed session's model); nil when the config names no default
    # @param save [#call] saves a session (a worker passes its state dir)
    # @param registry [Commands::Registry] the commands #run looks lines up in
    # @param model_for_run [Boolean] a one-shot `--resume ID --model X`: the
    #   model is this run's only, no command but /model saves it
    def initialize(engine:, turn_flow:, default_model:, save: ->(session) { session.save },
                   registry: SessionCommandCatalog.builtin_registry, model_for_run: false)
      @engine = engine
      @turn_flow = turn_flow
      @default_model = default_model
      @save = save
      @registry = registry
      @model_for_run = model_for_run
    end

    # @return [Commands::Registry]
    attr_reader :registry

    # What a bundle command's handler gets, and whether ctx.cache_confirm
    # asks: the text after the name (asking unless it has --yes), or a
    # params: command's checked values (Commands::Params#values; it never
    # asks: --yes is no field of it). The bundle test kit's too
    # (Testing::Bundle#command).
    # @return [Array(Object, Boolean)]
    # @raise [Commands::Params::Invalid]
    def self.bundle_args(entry, text, values, confirm)
      line = text.strip
      args = (line[0, entry.name.length].casecmp?(entry.name) ? line[entry.name.length..] : line).strip
      return [entry.params.values(text: args, given: values), false] if entry.params
      raise Commands::Params::Invalid, "takes no fields" unless values.nil?

      _, yes = CacheConfirm.split(args)
      [args, confirm && !yes]
    end

    # @param confirm [Boolean] a costly setting change asks first
    #   (CacheConfirm): true for a person at a web tab or
    #   a TUI; false applies it at once (chi send, a delegate, a plugin,
    #   chi -p)
    # @param as_parent [Boolean] a parent agent sent it (client cli:answer):
    #   a /continue yes is held to guardrails.parent_answers, as chi
    #   answer --option Continue is (Guardrails::ParentPolicy)
    # @param user_ui [Boolean] a user at a UI sent it (an attached TUI, the
    #   web; not a piped or marked one): only such a line loosens
    #   /parent-answers
    # @param values [Hash, nil] a params: command's fields sent by name (a
    #   form's), with +line+ the name alone
    # @param asked_by [Symbol, nil] :agent: the worker's line for the agent's
    #   approved plugin switch (plan D), passed to ReloadCommand#run
    # @param yours [Boolean] the line is the user's own (Worker::CommandQueuePart
    #   #yours?, never an agent's): only such a line changes /edits
    # @param cancelled [#call, nil] true once a `!cmd` is to stop (#shell)
    # @return [Result, nil] nil when +line+ is not one of these commands
    def run(line, confirm: true, as_parent: false, user_ui: false, values: nil, asked_by: nil, yours: false, cancelled: nil)
      text = line.to_s.strip
      entry = @registry.lookup(text)
      return nil unless entry&.handler

      # A card it shows names it (Engine#running_command).
      @engine.running_command(entry.name) do
        dispatch(entry, text, confirm:, as_parent:, user_ui:, values:, asked_by:, yours:, cancelled:)
      end
    end

    # /continue [yes|no|no, <reason>]: the continue offer's answer.
    def continue_command(text, as_parent: false)
      return reply("nothing to continue") unless @turn_flow.awaiting_continue?

      answer = text.delete_prefix(CONTINUE_COMMAND).strip
      continue_answer(answer.empty? ? CONTINUE_COMMAND : answer, as_parent: as_parent)
    end

    # Answer the pending continue offer (yes / no / no, <reason>).
    # @param as_parent [Boolean] a parent agent's answer: a yes its strategy
    #   doesn't allow is refused (the offer stays; decision :invalid)
    # @return [Result] resume: true on yes
    def continue_answer(text, as_parent: false)
      decision, reason = TurnFlow.continue_decision(text)
      if decision == :resume && as_parent &&
         (refusal = Guardrails::ParentPolicy.continue_refusal(strategy: Guardrails::ParentPolicy.for_session(@engine.session)))
        return reply(refusal, status: :error).tap { |result| result.decision = :invalid }
      end

      result = case decision
               when :resume then Result.new(status: :ok, changed: [], model_name: model_name, resume: true, shell: false)
               when :abort
                 @turn_flow.abort_continue!
                 save_session
                 reply("turn not continued; its work so far stays (!rollback erases it)", changed: [:messages])
               when :abort_with_reason
                 @turn_flow.abort_continue!(reason: reason)
                 save_session
                 reply("turn not continued; noted your reason", changed: [:messages])
               else
                 reply("answer yes, no, or no, <reason>", status: :error)
               end
      result.decision = decision
      result
    end

    private

    def dispatch(entry, text, confirm:, as_parent:, user_ui:, values: nil, asked_by: nil, yours: false, cancelled: nil)
      return run_bundle_command(entry, text, confirm: confirm, user_ui: user_ui, values: values) unless entry.source == "core"
      # A fallback (Entry#fallback) answers its words, with values too.
      return reply("#{entry.name} takes no fields", status: :error) unless values.nil? || entry.fallback

      # Only commands that may ask take the flag.
      return send(entry.id, text, confirm: confirm) if CONFIRMING.include?(entry.id)
      # Who sent it goes to its handler per call, never through an ivar:
      # an anytime command runs on another thread against this instance.
      return continue_command(text, as_parent: as_parent) if entry.id == :continue
      return parent_answers(text, user_ui: user_ui) if entry.id == :parent_answers
      return driver(text, user_ui: user_ui) if entry.id == :driver
      return reload(text, confirm: confirm, user_ui: user_ui, asked_by: asked_by) if entry.id == :reload
      return callback(text, as_parent: as_parent) if entry.id == :callback
      return edits(text, yours: yours) if entry.id == :edits
      return shell(text, cancelled: cancelled) if entry.id == :shell

      instance_exec(text, &entry.handler)
    end

    # The resolved ref (what the session stores and --alias/--default write).
    def model_name = @engine.effective_model_ref

    # Display the alias first with its ref; a served model also names its current id.
    def model_shown
      id = Degrade.call(:model, "served_id_unreadable") { @engine.served_model_id }
      name = @engine.model_alias
      shown = name && name != model_name ? "#{name} (#{model_name})" : model_name
      id ? "#{shown} → #{id}" : shown
    end

    # A bundle plugin's command: its handler gets the text after the name
    # (--yes kept); what it returns is the output (nil: nothing to show),
    # or [output, CacheConfirm::Confirm or nil] for a change that asks
    # first (ctx.cache_confirm), or a private command's ctx.reply (the
    # Result's reply, no output), and a raise is an error result. The
    # sender's +confirm+ (false once the line has --yes) reaches
    # ctx.cache_confirm through the thread (CacheConfirm.asking), and
    # +user_ui+ (a person at a UI typed it) ctx.user_typed? (UserTyped).
    # One with params: gets its values instead (#bundle_args: no --yes),
    # and a bad value is an error naming the field ("/share: cap: a
    # number"); the block does not run.
    def run_bundle_command(entry, text, confirm: false, user_ui: false, values: nil)
      args, confirm = self.class.bundle_args(entry, text, values, confirm)
      require_relative "plugin/conversation_change"
      raw, edited = Plugin::ConversationChange.watch do
        UserTyped.as(user_ui) { CacheConfirm.asking(confirm) { Plugin.private_command(entry.private_command) { entry.handler.call(args) } } }
      end
      # Its ctx.conversation edit changed the stored messages: the worker
      # saves them, the page reads them again, a rollback past it is closed.
      @turn_flow.note_conversation_changed if edited
      changed = edited ? [:messages] : []
      value = Plugin.command_value(entry, raw)
      return reply(nil, changed: changed).tap { |result| result.reply = value } if Plugin.reply?(value)

      output, ask = bundle_reply(value)
      reply(output, confirm: ask, changed: changed)
    rescue Commands::Params::Invalid => e
      output = "#{entry.name}: #{e.message}"
      output = "#{output}\n/help #{entry.name.delete_prefix("/")} lists its fields" if values.nil?
      reply(output, status: :error).tap { |result| result.field = e.field }
    rescue Plugin::CommandError => e
      reply("#{entry.name}: #{e.message}", status: :error).tap { |result| result.field = e.field }
    rescue StandardError => e
      reply("#{entry.name}: #{e.class}: #{e.message}", status: :error)
    end

    # A plugin command's return value as [output, confirm]: a String (or
    # anything, shown as text) or nil, or [text, Confirm/nil].
    def bundle_reply(value)
      if value.is_a?(Array) && value.any? { |part| Plugin.reply?(part) }
        raise Plugin::CommandError, "return ctx.reply(...) alone, not inside an Array"
      end

      if value.is_a?(Array) && value.size == 2 && (value[1].nil? || value[1].is_a?(CacheConfirm::Confirm))
        text, ask = value
        return [text.nil? ? nil : text.to_s, ask]
      end

      [value.nil? ? nil : value.to_s, nil]
    end

    def reply(output, status: :ok, changed: [], confirm: nil)
      Result.new(status: status, output: output, changed: changed, model_name: model_name, resume: false, shell: false,
                 confirm: confirm)
    end

    # Explicit escape hatch after a Ctrl-C: discard the salvaged partial
    # turn and restore the pre-turn checkpoint.
    def rollback
      offered = @turn_flow.awaiting_continue?
      return reply("nothing to rollback") unless @turn_flow.rollback!

      save_session
      result = reply("salvaged turn discarded; restored pre-turn state", changed: [:messages])
      # It discarded the turn a continue was offered for: that offer's no.
      result.decision = :abort if offered
      result
    end

    # The output goes into the conversation for the next turn, which saves it.
    # No parent-session marker: the user runs this, not the model. A worker's
    # `chi --model X` default is unset (Tools::Builtins.cli_model_unset). It
    # runs in the session's project env, as the model's execute does, until
    # +cancelled+ answers true (the user stopped it: Worker::ShellStop).
    def shell(text, cancelled: nil)
      command = text.delete_prefix(SHELL_BANG_PREFIX).strip
      return reply("!: please provide a shell command after '!'", status: :error) if command.empty?

      # Killed at the limit, never handed over: the output goes in a user
      # message, which no one reads a task id from (created_ids_in).
      env = Samagotchi::ProjectEnv.tools_env.merge(Samagotchi::Tools::Builtins.cli_model_unset)
      stop = cancelled ? { cancelled: cancelled, stop_reason: -> { :command_stopped } } : {}
      output = Samagotchi::Tools::Execute.call(command, env: env, on_timeout: :kill, **stop)
      @engine.append_messages([{ role: "user", content: "!(#{command})\n#{output}" }])
      # Rolling back past this would silently drop the command output.
      @turn_flow.note_conversation_changed
      Result.new(status: :ok, output: output, changed: [:messages], model_name: model_name, resume: false, shell: true)
    end

    # /guardrails: the rules (by source), what failed to load, the stored
    # approvals, numbered; /guardrails revoke N removes approval N.
    # /context, /context attach NAME, /context decline NAME
    # (ContextCandidateChoice.choose is the owner's only; a participant
    # cannot send a / line).
    def context_command(args)
      return reply(context_listing) if args.empty?

      action, name, extra = args.split(/\s+/, 3)
      action = action.downcase.to_sym
      unless %i[attach decline].include?(action) && name && extra.nil?
        return reply(ContextCandidateChoice::USAGE, status: :error)
      end

      status, output = ContextCandidateChoice.choose(action, name, session: @engine.session, state_dir: @engine.peer_state_dir,
                                                                   show_card: ->(**card) { @engine.show_card(**card) })
      reply(output, status: status)
    end

    # /context: what context_read without a name gives the model.
    def context_listing
      session = @engine.session
      return "no session yet" unless session

      peers = Tools::Peers.new(session_id: session.id, cwd: session.working_directory, state_dir: @engine.peer_state_dir)
      listing = Tools::ContextRead.call("", peers: peers)
      candidates = ContextCandidates.listing(session.id, project_root: session.project_root, project_id: session.project_id,
                                                         state_dir: @engine.peer_state_dir)
      candidates ? "#{listing}\n\n#{candidates}" : listing
    end

    def guardrails(args)
      return guardrails_revoke(args.delete_prefix("revoke").strip) if args.start_with?("revoke")
      return guardrails_wrong(args.sub(/\Awrong\b/, "").strip) if args.match?(/\Awrong(?:\s|\z)/)
      return reply("usage: /guardrails [revoke N | wrong [N]]", status: :error) unless args.empty?

      reply(guardrails_listing)
    end

    def guardrails_wrong(arg)
      unless arg.empty? || arg.match?(/\A[1-9]\d*\z/)
        return reply("usage: /guardrails wrong [N] (N from /guardrails)", status: :error)
      end

      index = arg.empty? ? 1 : arg.to_i
      entry = system_one_auto_allows[index - 1]
      return reply("no unlabelled System 1 auto-allows in this session (see /guardrails)") unless entry
      unless system_one_log.label(entry["id"], "should_have_asked")
        return reply("could not label System 1 auto-allow #{index} (see the guardrails log)", status: :error)
      end

      SystemOne::ApprovalLabel.save(SystemOne::Runs.for_sessions_dir(@engine.session_state_dir), entry["id"], SystemOne::ApprovalLabel::WRONG)

      call = shorten_call(entry["call"].to_s.gsub(/\s+/, " "))
      probability = entry["p"].nil? ? "unknown" : format("%.2f", entry["p"].to_f)
      reply("labelled auto-allow #{index}: #{entry["rule"]}: #{call} (p=#{probability}); " \
            "the rule will ask again until its record is rebuilt")
    end

    def system_one_log
      SystemOne::Log.new(dir: File.dirname(@engine.guardrail_approvals.path))
    end

    def system_one_auto_allows(entries = system_one_entries)
      session_id = @engine.session&.id
      return [] unless session_id

      entries.select do |entry|
        entry["session_id"] == session_id && entry["decision"] == "auto" && entry["answer"].nil?
      end.last(20).reverse
    end

    def system_one_entries
      log = system_one_log
      File.file?(log.path) ? log.entries : []
    end

    def system_one_listing(lines)
      entries = system_one_entries
      mode = Config.get("guardrails.system_one.mode").to_s
      return if mode == "off" && entries.empty?

      # The worker's (an Engine's) listing: the attached TUI and chi send load
      # this file too and never need the judgment client.
      require_relative "system_one/client"
      no_judgment = SystemOne::Client.no_judgment_reason(host_registry: @engine.host_registry, mode: mode)
      lines << (no_judgment ? "System 1 (#{mode}, but nothing is judged: #{no_judgment}):" : "System 1 (#{mode}):")
      auto_allows = system_one_auto_allows(entries)
      lines << "  auto-allows (this session, newest first; /guardrails wrong N):"
      if auto_allows.empty?
        lines << "    (none)"
      else
        auto_allows.each_with_index do |entry, index|
          call = shorten_call(entry["call"].to_s.gsub(/\s+/, " "))
          probability = entry["p"].nil? ? "unknown" : format("%.2f", entry["p"].to_f)
          lines << "    #{index + 1}. #{entry["rule"]}: #{call} (p=#{probability})"
        end
      end

      rules = entries.filter_map { |entry| entry["rule"] }.uniq.sort
      lines << "  records:"
      if rules.empty?
        lines << "    (none)"
      else
        rules.each do |rule|
          summary = SystemOne::Record.new(entries, rule: rule).summary
          counts = summary.reject { |key, _| key == :rule }.map { |key, value| "#{key}=#{value}" }.join(", ")
          lines << "    #{rule}#{" (per repo)" if SystemOne::Record.per_repo?(rule)}: #{counts}"
        end
      end
    end

    CALL_SHOWN = 100

    def shorten_call(call)
      call.length > CALL_SHOWN ? "#{call[0, CALL_SHOWN - 1]}…" : call
    end

    def guardrails_listing
      rules = @engine.guardrail_rules
      approvals = @engine.guardrail_approvals.entries
      lines = ["guardrails: #{rules.enabled? ? "on" : "off (guardrails.enabled: false; denies still apply)"}"]
      lines << if rules.mode == "strict" then "mode: strict (every rule votes)"
               else "mode: auto (rules marked strict only don't vote; guardrails.mode: strict in config.yml for those)"
               end
      name = @engine.guardrail_model_name
      key = @engine.model_key
      lines << "model: #{name || "none"} — #{Guardrails::ModelSize.describe(name, key)}"
      failures = @engine.guardrail_failures.list
      unless failures.empty?
        lines << "failed to load:"
        failures.each do |f|
          lines << "  #{f.what}: #{f.reason}#{" (required: every tool call is denied)" if f.required}"
        end
      end
      disabled = rules.rules.count { |rule| rules.disabled?(rule) }
      lines << "rules (#{rules.rules.size}#{", #{disabled} disabled" if disabled.positive?}):"
      lines << "  (none; add them under guardrails.rules in config.yml, or install a bundle that ships them)" if rules.rules.empty?
      rules.rules.each_with_index do |rule, idx|
        match = [
          ("tool #{rule.tools.join(",")}" if rule.tools),
          ("command /#{shorten_pattern(rule.command.source)}/" if rule.command),
          ("path #{rule.path}" if rule.path),
          ("git #{rule.git}" if rule.git),
          ("touches #{rule.touches}" if rule.touches),
          ("rm #{rule.rm}" if rule.rm),
          ("memory #{rule.memory}" if rule.memory),
          ("models #{rule.models.join(",")}" if rule.models),
          ("modes #{rule.modes.join(",")}" if rule.modes),
          ("skip_read_only" if rule.skip_read_only)
        ].compact.join(", ")
        off = "disabled (guardrails.disable) — " if rules.disabled?(rule)
        off ||= "(#{rule.modes.join(", ")} only) — " unless rule.for_mode?(rules.mode)
        off ||= "off for this model — " unless rule.for_model?(name, key)
        lines << "  #{idx + 1}. #{rule.id}: #{off}#{rule.verdict} (#{match}) — #{rule.reason} [#{rule.source}]"
      end
      rules.unmatched_disables.each { |entry| lines << "  guardrails.disable: #{entry} matches no rule" }
      lines << "  core: deny writes to the approval store and installed bundles; ask before editing config.yml or the hooks dir"
      lines << "approvals (#{approvals.size}):"
      lines << "  (none)" if approvals.empty?
      approvals.each_with_index { |entry, idx| lines << "  #{idx + 1}. #{approval_line(entry)}" }
      lines << "revoke one with /guardrails revoke N" unless approvals.empty?
      system_one_listing(lines)
      lines.join("\n")
    end

    PATTERN_SHOWN = 80

    # A regex source cut to PATTERN_SHOWN characters, the last one "…".
    def shorten_pattern(source)
      source.length > PATTERN_SHOWN ? "#{source[0, PATTERN_SHOWN - 1]}…" : source
    end

    def approval_line(entry)
      what = entry["key"] ? entry["key"].tr("\n", " ") : "any call rule #{entry["rule"]} asks about"
      where = if entry["scope"] == "session"
                place = entry["repo_root"] ? " in #{entry["repo_root"]}" : ""
                "session #{entry["session_id"].to_s[0, 8]}#{place}#{" with its env:" if entry["env"]}"
              elsif entry["repo"] then "in repo #{entry["repo"]}"
              else
                "in #{entry["repo_root"]}"
              end
      rule = entry["rule"] ? " (rule #{entry["rule"]}, #{entry["source"]})" : ""
      "#{entry["scope"]}: #{what} — #{where}#{rule}, #{entry["created_at"]}"
    end

    def guardrails_revoke(arg)
      return reply("usage: /guardrails revoke N (N from /guardrails)", status: :error) unless arg.match?(/\A\d+\z/)

      removed = @engine.guardrail_approvals.revoke(arg.to_i - 1)
      return reply("no approval #{arg} (see /guardrails)", status: :error) unless removed

      reply("revoked approval #{arg}: #{approval_line(removed)}")
    end

    def save_session
      save_setup(@engine.session) if @engine.session
    end

    # /llm-context (LLMContextCommand); :llm_context in changed when it set
    # the session's values.
    def llm_context(text, confirm: true)
      output, changed, ask = LLMContextCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                              .run(text.delete_prefix(LLM_CONTEXT_COMMAND), confirm: confirm)
      # What the model has of each item is the next turn's strategy's: the
      # working set goes out again (sent only when it differs).
      @engine.announce_working_set if changed
      reply(output, changed: changed ? [:llm_context] : [], confirm: ask)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /thinking (ThinkingCommand); :thinking in changed when it set the
    # session's level.
    def thinking(text, confirm: true)
      output, changed, ask = ThinkingCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                            .run(text.delete_prefix(THINKING_COMMAND), confirm: confirm)
      reply(output, changed: changed ? [:thinking] : [], confirm: ask)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /reasoning-history (ReasoningHistoryCommand); :reasoning_history in
    # changed when it set the session's level.
    def reasoning_history(text, confirm: true)
      output, changed, ask = ReasoningHistoryCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                                    .run(text.delete_prefix(REASONING_HISTORY_COMMAND),
                                                         confirm: confirm)
      reply(output, changed: changed ? [:reasoning_history] : [], confirm: ask)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /toolkit (ToolkitCommand); :toolkit in changed when it set the
    # session's toolkit.
    def toolkit(text, confirm: true)
      output, changed, ask = ToolkitCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                           .run(text.delete_prefix(TOOLKIT_COMMAND), confirm: confirm)
      reply(output, changed: changed ? [:toolkit] : [], confirm: ask)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /parent-answers (ParentAnswersCommand); :parent_answers in changed
    # when it set the session's own level.
    def parent_answers(text, user_ui: false)
      output, changed, status = ParentAnswersCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                                    .run(text.delete_prefix(PARENT_ANSWERS_COMMAND), user_ui: user_ui)
      reply(output, status: status, changed: changed ? [:parent_answers] : [])
    end

    # /driver (DriverCommand); :driver in changed when it named one.
    def driver(text, user_ui: false)
      output, changed, status = DriverCommand.new(engine: @engine, save: ->(session) { save_setup(session) })
                                             .run(text.delete_prefix(DRIVER_COMMAND), user_ui: user_ui)
      reply(output, status: status, changed: changed ? [:driver] : [])
    end

    # /reload (ReloadCommand): a user's at a UI, asking before a cache restart.
    def reload(text, confirm: false, user_ui: false, asked_by: nil)
      output, status, changed, ask = ReloadCommand.new(engine: @engine).run(text.delete_prefix(RELOAD_COMMAND), confirm:, user_ui:,
                                                                                                                  asked_by:)
      reply(output, status: status, changed: changed, confirm: ask)
    end

    # /working-set (WorkingSetCommand): an op that changes the conversation
    # (changed :messages: the worker saves it, the web reads it again)
    # closes the rollback window (a rollback past it would drop it
    # silently, as !cmd); a pin changes the session's working_set_pins.
    # Either way the working set goes out again (held after the command's
    # command_ran).
    def working_set(text)
      output, changed, status = WorkingSetCommand.new(engine: @engine, save: ->(_session) { save_session })
                                                 .run(text.delete_prefix(WORKING_SET_COMMAND))
      @turn_flow.note_conversation_changed if changed.include?(:messages)
      @engine.announce_working_set unless changed.empty?
      reply(output, status: status, changed: changed)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /edits (EditsCommand): a change (changed :messages: the worker saves
    # it, the web reads it again) closes the rollback window, as a
    # /working-set drop does, and the working set goes out again.
    def edits(text, yours: false)
      output, changed, status = EditsCommand.new(engine: @engine, save: ->(_session) { save_session })
                                            .run(text.delete_prefix(EDITS_COMMAND), yours: yours)
      @turn_flow.note_conversation_changed if changed.include?(:messages)
      @engine.announce_working_set unless changed.empty?
      reply(output, status: status, changed: changed)
    rescue ArgumentError => e
      reply(e.message, status: :error)
    end

    # /title (TitleCommand); :title in changed when it named the session or
    # cleared its name. A plain save: no setting moved, and it may run on
    # an anytime thread beside a turn.
    def title(text)
      output, changed, status = TitleCommand.new(engine: @engine).run(text.delete_prefix(TITLE_COMMAND))
      reply(output, status: status, changed: changed ? [:title] : [])
    end

    # /callback ADDRESS: the waiting sign-in it belongs to takes the
    # address's query (Engine#sign_in_callback). A parent agent's chi answer
    # doesn't finish the owner's sign-in. The answer never repeats the
    # address.
    def callback(text, as_parent: false)
      return reply("a parent agent doesn't finish this session's sign-in", status: :error) if as_parent

      address = text.delete_prefix(CALLBACK_COMMAND).strip
      if address.empty? || address.match?(/\s/)
        return reply("usage: /callback ADDRESS, on one line (the address the browser ended on)", status: :error)
      end

      settled, line = @engine.sign_in_callback(address)
      reply(line, status: settled ? :ok : :error)
    end

    # /objectives (ObjectivesCommand): nothing to save, an edit is a note file.
    def objectives(text)
      output, status = ObjectivesCommand.new(engine: @engine).run(text.delete_prefix(OBJECTIVES_COMMAND))
      reply(output, status: status)
    end

    # /recap on|off|default (RecapCommand); :recap in changed when this
    # session's own recap.enabled moved. It doesn't save: its host does on
    # a changed result (Worker#run_command).
    def recap_setting(text)
      output, changed, status = RecapCommand.new(engine: @engine).run(text.delete_prefix(RECAP_COMMAND))
      reply(output, status: status, changed: changed ? [:recap] : [])
    end

    # A session setting changed (/llm-context, /thinking, /reasoning-history):
    # saved with its model, unless that is this run's only.
    def save_setup(session)
      @engine.store_model!(session) unless @model_for_run
      @save.call(session)
    end

    # /model; a switch to another model asks first (CacheConfirm, cost
    # :full: the new model has no cache of the conversation), --yes applies.
    def model(text, confirm: true)
      suffix, yes = CacheConfirm.split(text.delete_prefix(MODEL_COMMAND), downcase: false)
      output, switched, ask = model_command("#{MODEL_COMMAND} #{suffix}", confirm: confirm && !yes)
      reply(output, changed: switched ? [:model] : [], confirm: ask)
    rescue ModelProfile::MissingModel => e
      # A model qualified with an unknown host: nothing switched.
      reply(e.message, status: :error)
    end

    # @param input [String] the /model line, --yes taken out
    # @param confirm [Boolean] a switch to another model asks first
    # @return [Array(String, Boolean, CacheConfirm::Confirm|nil)] the message,
    #   whether the model changed, and the confirm it asks for (nothing
    #   changed then)
    def model_command(input, confirm: false)
      suffix = input.delete_prefix(MODEL_COMMAND).strip
      if suffix.empty?
        return ["runtime model: #{model_shown}#{model_note}#{served_note}#{sampling_note}#{steer_cut_after_note}#{thinking_note}#{reasoning_history_note}#{notes_note}", false] if @default_model.nil? || model_name == @engine.model_ref_for(@default_model)

        return ["runtime model: #{model_shown}#{model_note("default: #{@default_model}")}#{served_note}#{sampling_note}#{steer_cut_after_note}#{thinking_note}#{reasoning_history_note}#{notes_note}", false]
      end

      # Parse flags: --default and --alias <name> / --alias=<name> (tolerant order)
      tokens = suffix.split(/\s+/)
      persist_default = false
      alias_name = nil
      alias_seen = false
      model_parts = []
      i = 0
      while i < tokens.length
        tok = tokens[i]
        if tok == "--default"
          persist_default = true
          i += 1
        elsif tok == "--alias"
          return ["multiple --alias flags are not supported: #{ALIAS_USAGE}", false] if alias_seen

          alias_seen = true
          nxt = tokens[i + 1]
          return ["--alias requires a name: #{ALIAS_USAGE}", false] if nxt.nil? || nxt.strip.empty? || nxt.start_with?("-")

          alias_name = nxt.strip
          i += 2
        elsif tok.start_with?("--alias=")
          return ["multiple --alias flags are not supported: #{ALIAS_USAGE}", false] if alias_seen

          alias_seen = true
          val = tok.delete_prefix("--alias=").strip
          return ["--alias requires a name: #{ALIAS_USAGE}", false] if val.empty? || val.start_with?("-")

          alias_name = val
          i += 1
        else
          model_parts << tok
          i += 1
        end
      end

      arg = model_parts.join(" ").strip

      if alias_name
        return ["--alias requires a model name: #{ALIAS_USAGE}", false] if arg.empty?
        return ["--alias cannot be combined with clear/default/none/off", false] if ConfigFile::RESERVED_MODEL_ALIASES.include?(arg.downcase)

        # Validate the alias before switching, so a bad one changes nothing.
        invalid = ConfigFile.model_alias_error(alias_name, arg)
        return ["invalid alias: #{invalid}", false] if invalid

        ask = confirm && model_ask(arg, input, explicit: true)
        return ask if ask

        switch_model(arg, persist_default: persist_default, explicit: true)

        begin
          previous = ConfigFile.write_model_alias!(alias_name, model_name)
        rescue ArgumentError => e
          return ["invalid alias: #{e.message} (runtime model set to #{model_shown}#{model_note})", true]
        rescue StandardError => e
          return ["runtime model set to #{model_shown}#{model_note} but failed to persist alias: #{e.message}", true]
        end

        key = alias_name.strip.downcase
        warn_prefix = previous ? "warning: overwriting alias '#{key}' (#{previous} -> #{model_name}); " : ""
        base = persist_default ? "runtime model set to #{model_shown}#{model_note} and default updated#{thinking_note}#{reasoning_history_note}" : "runtime model set to #{model_shown}#{model_note}#{thinking_note}#{reasoning_history_note}"
        ["#{warn_prefix}#{base}; alias '#{key}' -> '#{model_name}' persisted", true]
      else
        return ["--default requires a model name: usage /model --default <name> or /model <name> [--default]", false] if arg.empty?

        if ConfigFile::RESERVED_MODEL_ALIASES.include?(arg.downcase)
          return ["--default cannot be combined with clear/default/none/off", false] if persist_default

          @engine.marking_model_failure(arg) { raise ModelProfile::MissingModel, "no default model is configured (set default.model in config.yml, or /model <name> --default)" } if @default_model.nil?

          ask = confirm && model_ask(@default_model, input)
          return ask if ask

          switch_model(@default_model)
          return ["runtime model reset to #{model_shown}#{model_note}#{thinking_note}#{reasoning_history_note}#{notes_note}", true]
        end

        ask = confirm && model_ask(arg, input, explicit: true)
        return ask if ask

        switch_model(arg, persist_default: persist_default, explicit: true)
        if persist_default
          ["runtime model set to #{model_shown}#{model_note} and default updated#{thinking_note}#{reasoning_history_note}#{notes_note}", true]
        else
          ["runtime model set to #{model_shown}#{model_note}#{thinking_note}#{reasoning_history_note}#{notes_note}", true]
        end
      end
    end

    # The reply that asks before switching to +name+ (CacheConfirm), including
    # session-setting effects; nil when the switch can go ahead.
    # @param line [String] the /model line as typed (its flags too), --yes taken out
    def model_ask(name, line, explicit: false)
      require_relative "model_switch_effects"
      ref = @engine.marking_model_failure(name) { @engine.model_switch_ref(name) }
      cost = ref == model_name ? @engine.model_alias_switch_cost(name, ref, explicit: explicit) : :full
      effects = ModelSwitchEffects.for(@engine, name, explicit: explicit)
      step = CacheConfirm.ask(line: line, cost: cost, changed: !cost.nil? || effects.any?, engine: @engine,
                              kind: :model, subject: name, notes: effects)
      return nil unless step

      ["runtime model: #{model_shown}\n#{step.title}\n#{step.text}", false, step]
    end

    # Engine owns the switch; the session keeps the new model and its effects.
    # What the effects changed is said in the conversation (a notice a line),
    # not in the reply: every UI shows both, and would say it twice.
    def switch_model(name, persist_default: false, explicit: false)
      require_relative "model_switch_effects"
      require_relative "model_alias_switch"
      effects = ModelSwitchEffects.for(@engine, name, explicit: explicit)
      was_ref = model_name
      was_name = @engine.effective_model_name
      was_typed = @engine.typed_model_name
      @engine.marking_model_failure(name) { @engine.switch_model!(name, persist_default: persist_default) }
      @engine.forget_image_refusal!
      ModelSwitchEffects.apply(@engine, effects)
      ModelAliasSwitch.announce(@engine, from_ref: was_ref, from_name: was_name, from_typed: was_typed) if @engine.history?
      ModelSwitchEffects.announce(@engine, effects)
      @default_model = @engine.default_model_name if persist_default
      persist_session_model
      @engine.announce_switched_context!
      @engine.metrics.persist(state_dir: @engine.session_state_dir)
    end

    def persist_session_model
      session = @engine.session
      return unless session

      @model_for_run = false
      @engine.store_model!(session)
      Degrade.call(:model, "model_switch_save_failed") { @save.call(session) }
    end

    # "; served: <name>" when the server serves another model than asked
    # and its host's served: doesn't expect it.
    def served_note
      Degrade.call(:model, "served_note_failed", fallback: "") do
        served, asked = @engine.served_model
        ServedModel.differs?(asked, served) && !@engine.served_expected?(served) ? "; served: #{served}" : ""
      end
    end

    # "; sampling: temperature=0.6 (hosts.work)" when the model has any.
    def sampling_note
      Degrade.call(:model, "sampling_note_failed", fallback: "") do
        summary = @engine.sampling_summary
        summary ? "; sampling: #{summary}" : ""
      end
    end

    # "; steer cut: after 60 s (models: qwen)", or "; steer cut: never
    # (hosts.splash)" for 0 or less, when the model has one configured;
    # "" for the default.
    def steer_cut_after_note
      Degrade.call(:model, "steer_cut_note_failed", fallback: "") do
        summary = @engine.steer_cut_summary
        summary ? "; steer cut: #{summary}" : ""
      end
    end

    # "; notes: model_notes_deepseek (system, 612 chars)": the model notes
    # the session's prompt carries (after a switch, the ones the new
    # model's prompt loads); "" without any.
    def notes_note
      Degrade.call(:model, "notes_note_failed", fallback: "") do
        text = PromptNote.text(@engine.prompt_notes)
        text.empty? ? "" : "; notes: #{text}"
      end
    end

    # "; thinking: off (models: qwen)" when the model has a level set.
    def thinking_note
      Degrade.call(:model, "thinking_note_failed", fallback: "") do
        summary = @engine.thinking_summary
        summary ? "; thinking: #{summary}" : ""
      end
    end

    # "; reasoning history: drop (models: qwen)" when the chat model has a
    # level set.
    def reasoning_history_note
      Degrade.call(:model, "reasoning_history_note_failed", fallback: "") do
        summary = @engine.reasoning_history_summary
        summary ? "; reasoning history: #{summary}" : ""
      end
    end

    # " (default: x, profile=qwen36, name)": +extra+ and the prompt profile,
    # which a chat host's model doesn't have (its loop uses none); "" when
    # there is neither.
    def model_note(extra = nil)
      parts = [extra, (profile_note unless chat_model?)].compact
      parts.empty? ? "" : " (#{parts.join(", ")})"
    end

    def chat_model?
      Degrade.call(:model, "chat_model_unresolved", fallback: false) do
        @engine.chat_model?
      end
    end

    # "profile=qwen36, server (chat_template)": the profile and where it came from.
    def profile_note
      resolution = @engine.profile_resolution
      "profile=#{resolution.profile.name}, #{resolution.label}"
    end

    # @param filter [String] only ids containing it (any case); "" lists
    #   up to MODELS_PER_HOST per host
    def models_listing(filter = "")
      needle = filter.downcase
      registry = @engine.host_registry
      # Aggregate across all hosts (lazy discovery, skip-on-error)
      results = registry.list_all_models
      return "no hosts configured" if results.nil? || results.empty?

      aliases = ConfigFile.model_aliases
      by_model = Hash.new { |h, k| h[k] = [] }
      # A bare alias shows next to its id on every host, a host:model one
      # only under its host.
      aliases.each do |alias_name, model_id|
        host, bare = registry.parse_qualified_model(model_id)
        by_model[host ? "#{host}:#{bare}".downcase : model_id.downcase] << alias_name
      end
      by_model.each_value { |v| v.uniq!; v.sort! }

      seen = Set.new
      lines = []
      host_rows = HostModel.rows(results, registry.entries)
      # Sort hosts for deterministic output
      results.keys.sort.each do |hname|
        data = results[hname]
        host_label = "#{hname} (#{data.host}:#{data.port})"
        # Declared ids (hosts.<name>.models) first, as "(config)", never cut
        # by MODELS_PER_HOST; a host that failed keeps only those, as
        # "(config, host down)" under its unreachable line.
        rows = host_rows.fetch(hname, [])
        if data.error
          lines << "#{host_label} — unreachable: #{data.error}"
          next if rows.empty?
        elsif rows.empty?
          lines << "#{host_label} — no models discovered"
          next
        end
        declared = []
        shown = []
        batch_variants = batch_variant_ids(rows, needle)
        rows.each do |row|
          identifier = row.id.to_s.empty? ? "unknown" : row.id
          seen << identifier.to_s.downcase
          # also track host-qualified seen for orphan logic
          seen << "#{hname}:#{identifier}".downcase
          next if !row.configured && batch_variants.include?(identifier)
          next unless needle.empty? || identifier.to_s.downcase.include?(needle)

          (row.configured ? declared : shown) << [row, identifier]
        end
        served_line = served_models_line(hname, data, by_model, needle)
        next if declared.empty? && shown.empty? && !served_line

        lines << "#{host_label}:" unless data.error
        lines << served_line if served_line
        hidden = needle.empty? ? [shown.size - MODELS_PER_HOST, 0].max : 0
        (declared + shown.first(shown.size - hidden)).each do |row, identifier|
          raw = row.info&.raw || {}
          raw_status = raw["status"] || raw[:status]
          status = raw_status.is_a?(Hash) ? (raw_status["value"] || raw_status[:value] || raw_status["status"] || raw_status[:status]) : raw_status
          status = ["config", status].reject { |s| s.to_s.empty? }.join(", ") if row.configured
          status = "#{status}, host down" if row.unavailable
          base = status.to_s.empty? ? "  #{identifier}" : "  #{identifier} (#{status})"
          alias_list = (by_model[identifier.to_s.downcase] || []) + (by_model["#{hname}:#{identifier}".downcase] || [])
          alias_list.uniq!
          lines << (alias_list.empty? ? base : "#{base} (alias: #{alias_list.join(", ")})")
        end
        batch = batch_variants.count { |id| needle.empty? || id.downcase.include?(needle) }
        batch_note = "#{batch} :batch variant#{"s" unless batch == 1}"
        if hidden.positive?
          more = batch.positive? ? "#{hidden} more, plus #{batch_note}" : "#{hidden} more"
          lines << "  … and #{more}; /models <text> lists the ids containing <text>"
        elsif batch.positive?
          lines << "  … plus #{batch_note}; /models :batch lists them"
        end
      end
      # Warnings for unreachable hosts are already in lines; no failover
      # A served target (main:served) is no orphan: it names no listed id.
      orphans = aliases.reject do |_, model_id|
        registry.served?(model_id) || seen.include?(model_id.downcase) || seen.include?(registry.parse_qualified_model(model_id).last.downcase)
      end
      unless orphans.empty? || !needle.empty?
        lines << ""
        lines << "orphan aliases (target not discovered):"
        orphans.sort.each { |alias_name, model_id| lines << "  #{alias_name} -> #{model_id}" }
      end
      lines = [needle.empty? ? "no models discovered" : "no model ids contain #{filter.inspect}"] if lines.empty?
      lines.join("\n")
    rescue StandardError => e
      "unable to list models: #{e.message}"
    end

    # A host's served row for /models ("  served → q8 (alias: splash)"):
    # only when its own listing names exactly one id (ServedLookup.one_id),
    # and +needle+ is blank or in `served` or the id; nil otherwise. An
    # alias of host:served (or of a bare `served`, on the default host)
    # shows on it.
    def served_models_line(hname, data, by_model, needle)
      # Here, not at load: the testing kit loads this file, not the registry's.
      require_relative "served_lookup"
      id = data.error ? nil : ServedLookup.one_id(data.models)
      return nil unless id && (needle.empty? || ServedRef::WORD.include?(needle) || id.downcase.include?(needle))

      # by_model's keys are downcased (the registry downcases host names too).
      aliases = by_model.fetch("#{hname}:#{ServedRef::WORD}".downcase, [])
      aliases += by_model.fetch(ServedRef::WORD, []) if hname == @engine.host_registry.default_entry&.name
      base = "  #{ServedRef::WORD} → #{id}"
      aliases.empty? ? base : "#{base} (alias: #{aliases.uniq.join(", ")})"
    end

    # OpenRouter lists a "<id>:batch" variant next to many ids (71 of 457 on
    # 2026-09-23), which only repeats the model. The ids of such variants
    # whose plain id is listed too, unless the filter asks for batch.
    def batch_variant_ids(models, needle)
      return Set.new if needle.include?("batch")

      # Any case: a declared id keeps its own spelling (HostModel.rows).
      ids = models.map { |entry| entry.id.to_s }
      plain = ids.to_set(&:downcase)
      ids.select { |id| id.downcase.end_with?(":batch") && plain.include?(id.downcase.delete_suffix(":batch")) }.to_set
    end
  end
end
