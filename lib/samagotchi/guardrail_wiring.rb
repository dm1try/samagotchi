# frozen_string_literal: true

require "securerandom"
require "yaml"

require_relative "answered_model"
require_relative "config"
require_relative "log"
require_relative "guardrails"
require_relative "guardrails/parent_approvals"
require_relative "guardrails/parent_policy"
require_relative "model_match"
require_relative "bundle_manifest"
require_relative "version"
require_relative "hooks"
require_relative "edit_preview"
require_relative "system_one"
require_relative "tool_activity"
require_relative "turn_origin"
require_relative "grants"
require_relative "participant_turn_mode"
require_relative "unanswered_limit"

module Samagotchi
  # An Engine's tool guardrails: who can approve (the interface), the YAML
  # rules (config.yml's and installed bundles', reloaded on a file change),
  # the load failures, the protected paths, the approvals store, the context
  # a tool call is judged in, the approval question, and the Gate the tool host
  # asks before every tool call.
  #
  # What it needs from the Engine comes through lookups, read at call time;
  # what it needs of a turn (its author, participant mode, git facts,
  # origin) comes with the turn's TurnContext, which the Gate is given per
  # call. It keeps no per-turn state.
  class GuardrailWiring
    # What #begin_turn decides for a turn, once (Engine#begin_turn puts it
    # in the TurnContext): its Guardrails::GitInfo (asked afresh), the
    # participant's Participants::Entry and their turn's mode (nil both for
    # the owner's turns).
    TurnStart = Data.define(:git, :participant, :mode)

    # @return [Guardrails::LoadFailures] what failed to load (hooks, rules)
    attr_reader :failures

    # @return [Guardrails::Approvals]
    attr_reader :approvals

    # @param scratch   [Boolean] a `chi scratch` session (writes into the memories are denied)
    # @param tools     [#call] → Tools::Registry: an approval's plugin label.
    #   A lookup: the Engine builds its wiring (and so the load failures its
    #   hooks are loaded into, ExtensionLoad) before its tools and hooks.
    # @param session   [#call] → Session, nil
    # @param cancelled [#call] → Boolean, whether the running turn is cancelled
    # @param ask       [#call] (fields) → the answer; the Engine's question flow
    # @param notify    [#call] (message) → shows a guardrails line in every UI
    #   (a bundle's rules kept because it needs a newer chi)
    # @param system_one [#call] → SystemOne::Client or nil: the judgment client
    #   (nil while `guardrails.system_one.mode` is off or no host is set)
    # @param system_one_message [#call] → SystemOne::Client or nil: the same
    #   judge for the second question, an approval given in the message
    # @param more_lines [#call] (TurnContext) → Boolean, whether another line
    #   came for the running turn after its prompt, merged or still waiting
    #   (a wiring that isn't told takes it as so, and shows the card)
    # @param system_one_runs [#call] → SystemOne::Runs or nil: where labels
    #   and what an ask led to are saved
    # @param cancel_controller [#call] → the running turn's CancellationController, nil
    # @param participant [#call] (author) → the participant's
    #   Participants::Entry (participants.json: their name, their grant's
    #   mode), nil for none
    # @param clock [#call] → Time a participant's invite is checked at
    #   (ParticipantTurnMode), the Engine's SessionParticipants#now
    def initialize(scratch:, tools:, session:, cancelled:, ask:, notify: ->(_message) {}, system_one: -> {},
                   system_one_message: -> {}, more_lines: ->(_turn) { true },
                   system_one_runs: -> {}, cancel_controller: -> {}, participant: ->(_author) {}, clock: -> { Time.now })
      @scratch = scratch
      @tools_lookup = tools
      @session_lookup = session
      @cancelled_lookup = cancelled
      @ask = ask
      @notify = notify
      @system_one = system_one
      @system_one_message = system_one_message
      @more_lines = more_lines
      @system_one_runs = system_one_runs
      @cancel_controller = cancel_controller
      @participant = participant
      # → Time: what a participant's invite is current at (the Engine's
      # SessionParticipants clock).
      @clock = clock
      # Bundle name → the rules last loaded from it whole, kept while the
      # installed version needs a newer chi; [name, version] said so once.
      @loaded_bundle_rules = {}
      @kept_noticed = {}
      # What was wrong with config.yml when the rules were loaded, and the
      # broken version told last (#broken_config).
      @config_problem = nil
      @config_noticed = nil
      @failures = Guardrails::LoadFailures.new
      @rules_mutex = Mutex.new
    end

    # Who can answer an approval: :worker or :non_interactive (the
    # default, so a bare Engine denies instead of waiting for nobody). Set
    # by the host (TerminalUI, Worker).
    def interface
      @interface || :non_interactive
    end

    def interface=(value)
      value = value.to_sym
      raise ArgumentError, "unknown interface #{value}" unless Guardrails::Context::INTERFACES.include?(value)

      @interface = value
    end

    # The approval scopes a scratch session offers: nothing outlives it.
    SCRATCH_SCOPES = %w[once session].freeze

    # Where the approval store lives: beside Session's state dir
    # ($XDG_STATE_HOME/samagotchi/guardrails/). A scratch session reads
    # it but keeps its own session approvals in memory.
    def state_dir=(state_dir)
      @approvals = Guardrails::Approvals.new(dir: Guardrails::Approvals.dir_for(state_dir))
      @approvals = Guardrails::Approvals::InMemory.new(@approvals) if @scratch
      @system_one_log = nil
      @protected = nil
    end

    # A turn starts (Engine#begin_turn, before it is published): the git
    # facts read afresh, and a participant's turn's mode decided once for
    # the whole turn from its origin (Engine#run_turn's TurnOrigin; nil or a
    # Hash is read as one, TurnOrigin.of). Nothing is kept here.
    # @param session [Session, nil] the turn's
    # @return [TurnStart]
    def begin_turn(origin, session:)
      author = TurnOrigin.of(origin).participant_author
      entry = author && @participant.call(author)
      TurnStart.new(git: Guardrails::GitInfo.new, participant: entry,
                    mode: author && participant_turn_mode(session, entry))
    end

    # A participant's turn's mode: PAIR (it acts under the owner's
    # guardrails, PairBoundary) when ParticipantTurnMode says :pair, else
    # REFUSED (no current invite, an older chi's read-only one, no session,
    # the owner's own Verify fresh child: ParticipantRefusal). Never nil
    # for a participant's turn: the tools scrub the owner's env on any mode.
    def participant_turn_mode(session, entry)
      ParticipantTurnMode.of(entry: entry, session: session, now: @clock.call) == :pair ? PAIR : REFUSED
    end

    # A participant's turn's modes (TurnContext#participant_mode).
    PAIR = :pair
    REFUSED = :refused
    private :participant_turn_mode

    # The gate every tool call asks first, given the call's TurnContext
    # (Guardrails::Gate#evaluate's context:): its judged context (#context),
    # its checks (#checks) and its approval (#request_approval) are that
    # turn's.
    # @param hooks [Hooks::Registry, nil] the voters (the Engine's)
    # @param tools [Tools::Registry, nil] the session's tools (the Engine's)
    # @return [Guardrails::Gate]
    def gate(hooks:, tools:)
      Guardrails::Gate.new(
        hooks: hooks,
        tools: tools,
        context_for: ->(turn) { context(turn) },
        approver: ->(verdict, turn) { request_approval(verdict, turn) },
        approvals_lookup: -> { @approvals },
        checks_for: ->(turn) { checks(turn) }
      )
    end

    # The gate's core checks, in order. A delegate child's boundary comes
    # before the rules, so its ask keeps the child-boundary rule id (and
    # its once/session scopes) when a strict rule asks too. The
    # participant's boundary comes before both, by the turn's mode: a pair
    # turn's (PairBoundary), else every call denied (ParticipantRefusal).
    # Either is a no-op for the owner's turns.
    # @param turn [TurnContext] the call's turn
    def checks(turn)
      rules = self.rules
      [@failures, participant_boundary(turn), rules.hook_asks, protected_paths,
       (@scratch_writes ||= Guardrails::ScratchWrites.new if @scratch), child_boundary(turn), rules].compact
    end

    # The boundary for a participant's turn in this session (#checks), by
    # the turn's mode.
    def participant_boundary(turn)
      return pair_boundary(turn) if turn.participant_mode == PAIR

      Guardrails::ParticipantRefusal.new(author: -> { turn.author })
    end

    # A participant's pair turn's boundary (Guardrails::PairBoundary): a
    # no-op unless +turn+'s author is a participant's.
    def pair_boundary(turn)
      Guardrails::PairBoundary.new(author: -> { turn.author }, root: -> { boundary_root(turn.git) })
    end

    # The delegate child's boundary (Guardrails::ChildBoundary), on +turn+'s
    # git facts; nil for any other session.
    def child_boundary(turn)
      return nil unless @session_lookup.call&.delegate?

      git = turn.git
      Guardrails::ChildBoundary.new(
        root: -> { boundary_root(git) },
        worktrees: -> { (root = boundary_root(git)) ? git.worktrees(root) : [] },
        common_dir: -> { (root = boundary_root(git)) && git.common_dir(root) },
        branch: -> { (root = boundary_root(git)) && git.branch(root) }
      )
    end

    # The YAML rules: config.yml's `guardrails:` section (rules, disable) and
    # installed bundles'. One that doesn't parse is a required load failure
    # (every call is denied). Read again when one of those files changed
    # (a stat of each per tool call), so a long-lived worker follows edits.
    # A config.yml that doesn't parse keeps the last good rules (#broken_config).
    # @return [Guardrails::Rules]
    def rules
      @rules_mutex.synchronize do
        stamp = rules_stamp
        # An unreadable config.yml can be readable again with the same stamp.
        if @rules.nil? || stamp != @rules_stamp || (@config_problem && @config_problem != ConfigFile.problem)
          @failures.drop(:rules)
          @rules = load_rules
          @rules_stamp = stamp
        end
        @rules
      end
    end

    # Installed bundles' guardrails/*.yml, by bundle name then file name.
    # A file that is missing, changed since install (sha256) or doesn't
    # parse is a required load failure. A bundle whose requires_chi this
    # chi doesn't meet isn't read (its rules may use keys this chi doesn't
    # know): the rules last loaded from it stay (#too_new_bundle_rules).
    def bundle_rules
      require_relative "installed_bundles"
      rules = []
      InstalledBundles.standings(holding: :guardrails) do |standing|
        bundle_name = standing.name
        bundle = standing.record
        if standing.unreadable?
          why = standing.refusal.text
          Log.warn(:guardrails, "bundle_rules_invalid", echo: "[samagotchi:guardrails] bundle #{bundle_name}: #{why}", bundle: bundle_name)
          @failures.add("rules (bundle #{bundle_name})", why, required: true, group: :rules)
          next
        end
        if standing.too_new?
          rules.concat(too_new_bundle_rules(bundle_name, bundle.manifest, standing.refusal.text))
          next
        end
        installed = InstalledBundles::Dir.new(name: bundle_name)
        loaded = []
        whole = true
        bundle.guardrails.sort.each do |basename, sha|
          what = "rules #{basename} (bundle #{bundle_name})"
          path = File.join(installed.guardrails_dir, basename)
          begin
            refusal = installed.file_refusal(:guardrails, basename, sha)
            raise Guardrails::Rules::ParseError, refusal.text if refusal

            doc = YAML.safe_load_file(path)
            raise Guardrails::Rules::ParseError, "expected a mapping with rules:" unless doc.is_a?(Hash)

            loaded.concat(Guardrails::Rules.parse(doc["rules"], source: "bundle #{bundle_name}"))
          rescue Guardrails::Rules::ParseError, Psych::Exception => e
            Log.warn(:guardrails, "rules_file_invalid", echo: "[samagotchi:guardrails] #{what}: #{e.message}", bundle: bundle_name, file: basename.to_s)
            @failures.add(what, e.message, required: true, group: :rules)
            whole = false
          end
        end
        rules.concat(loaded)
        @loaded_bundle_rules[bundle_name] = loaded if whole
      end
      rules
    rescue StandardError => e
      Log.error(:guardrails, "bundle_rules_failed", echo: "[samagotchi:guardrails] failed to read installed bundles' rules: #{e.class}: #{e.message}", error: e.class.name)
      @failures.add("bundle rules", "#{e.class}: #{e.message}", required: true, group: :rules)
      rules || []
    end

    def protected_paths
      @protected ||= begin
        require_relative "installed_bundles"
        require_relative "context_sources"
        require_relative "peer_mailbox"
        require_relative "chi_home"
        require_relative "chi_shim"
        require_relative "paths"
        require_relative "guardrails/chi_dirs"
        Guardrails::ProtectedPaths.new(
          store_dir: File.dirname(@approvals.path),
          bundles_dir: InstalledBundles.dir,
          config_path: Samagotchi::ConfigFile.global_path,
          hooks_dir: Hooks::Loader.hooks_dir,
          context_dir: ContextSources.root,
          mailbox_dir: PeerMailbox.root,
          runs_dir: File.join(File.dirname(@approvals.path, 2), "system_one"),
          home_path: ChiHome.path,
          shim_path: ChiShim.path,
          plugins_dir: Paths.plugins_dir,
          schedules_path: Guardrails::ChiDirs.schedules_file
        )
      end
    end

    # The context the gate sees for a tool call of +turn+ now: the process
    # cwd, the session, the interface, the turn's origin and git facts.
    # @param turn [TurnContext]
    # @return [Guardrails::Context]
    def context(turn)
      Guardrails::Context.new(cwd: Dir.pwd, session_id: @session_lookup.call&.id, interface: interface,
                              origin: turn.origin.wire, git: turn.git)
    end

    # Ask the user to approve a call the gate voted `ask` on, through the
    # question flow (the attached TUI, the web). Settles the
    # verdict: allow with the picked scope, or deny with a note for the
    # model. A --non-interactive run has no one to ask and denies at once.
    # @param verdict [Guardrails::Verdict]
    # @param turn [TurnContext, nil] the call's turn (its author, the
    #   participant's name, how long the card waits); nil: the owner's, no limit
    # @return [Guardrails::Verdict]
    def request_approval(verdict, turn = nil)
      if interface == :non_interactive
        return verdict.settle!(:deny, decided_by: "no one", note: "No one to approve it (non-interactive run).",
                                      advice: Guardrails::Verdict::NOBODY_TO_ASK)
      end

      # A plugin tool is asked about by its targets:' label:, else its
      # label, as its row shows it; a call that acts as another tool (an MCP
      # tool behind call_tool) by that tool's label, else (none registered)
      # by its name (Approval.payload).
      acts_as = verdict.targets&.acts_as
      label = verdict.targets&.label ||
              ToolActivity.plugin_label(acts_as || verdict.call[:name].to_s, registry: @tools_lookup.call)
      # verdict.call is the call that will run (a hook may have replaced it).
      # A participant's turn's ask names them and offers once only
      # (Approval.payload's author:), whichever session it is.
      author = turn&.author
      payload = Guardrails::Approval.payload(verdict, label: label, preview: approval_preview(verdict.call),
                                                      only: (SCRATCH_SCOPES if @scratch), author: author,
                                                      author_name: (turn.participant&.name if author))
      # A call on chi's own config, hooks or guardrails is the user's to
      # allow, never a parent agent's (Guardrails::ParentPolicy).
      payload[:user_only] = Guardrails::ParentApprovals.protected_facts?(payload[:approval])
      # System 1: the ask is judged before the user sees it, and in `on` mode
      # one that passes every gate is allowed once without reaching them
      # (docs/guardrails.md, "System 1").
      judgment = begin
        system_one_judge(payload, turn: turn, targets: verdict.targets,
                                  ask_user: verdict.fresh_ask? || verdict.second_rule_ask?, other_rules: verdict.other_ask_rules)
      rescue LLM::RequestCancelled
        return turn_stopped(verdict)
      end
      # A turn stopped while the judge was asked opens no card.
      if judgment&.dig(:stopped) || @cancelled_lookup.call
        system_one_uncount(judgment)
        return turn_stopped(verdict)
      end

      if judgment && judgment[:auto]
        verdict.judgment = judgment.slice(:id, :p, :via, :asked_p).compact
        verdict.settle!(:allow, decided_by: "system one")
        verdict.scope = "once"
        return verdict
      end

      # The card and the session file carry the facts as the hash they were.
      # Its id is given here, so only an answer to this very question counts.
      question_id = SecureRandom.uuid
      answer = @ask.call(payload.merge(id: question_id, approval: payload[:approval].to_h,
                                       closes_after: UnansweredLimit.minutes(turn)))
      answer = Guardrails::Approval.own_answer(answer, question_id)
      system_one_label(judgment, answer, payload)
      Guardrails::Approval.settle(verdict, answer, payload[:approval].scopes)
    end

    private

    # The deny for a call whose turn was stopped before its ask reached the
    # user (as Guardrails::Gate words one stopped before the vote).
    def turn_stopped(verdict)
      verdict.settle!(:deny, decided_by: "core", note: "The turn was stopped before the user was asked.")
    end

    # The judgments log (SystemOne::Log), beside the approvals store; nil
    # while there is no store dir.
    def system_one_log
      return nil if @approvals.nil?

      @system_one_log ||= SystemOne::Log.new(dir: File.dirname(@approvals.path))
    end

    # System 1's judgment of an ask, written to the log before the user is
    # asked, with the decision it led to: "auto" (it answered for the user),
    # "asked" (on mode, the user decides) or "audit" (audit mode). A
    # participant's turn (review or pair) is never judged, so never
    # auto-allowed: its asks go to the owner. No client (mode off, no
    # host) means no line at all. A judgment that fails is logged with p nil,
    # so the failures are in the log too.
    # With +ask_user+ (a fresh ask, a second rule's) it is judged and logged, never answered;
    # so is a call the judge wasn't shown whole (ApprovalQuestion::Look).
    # +other_rules+ are the ids of the other rules asking about the same call.
    # +turn+ is the call's TurnContext, nil outside a turn.
    # @return [Hash, nil] {id:, p:, auto:}, with {via: "message", asked_p:}
    #   when the user's message asked for the call and {stopped: true} when a
    #   Stop cut that second ask; nil when nothing was written
    def system_one_judge(payload, turn: nil, targets: nil, ask_user: false, other_rules: nil)
      return nil if Speaker.participant_author?(turn&.author)

      client = @system_one.call
      log = system_one_log
      return nil if client.nil? || log.nil?

      approval = payload[:approval]
      # The judgments log is read once for this ask: the state's examples and
      # the record gate both use these entries. The judgment of the ask being
      # judged is written after it, so the examples are always earlier asks.
      entries = log.entries
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # A scratch session saves no run, so nothing hangs a later line on one.
      run_id = SystemOne::Runs.new_id(SystemOne::ApprovalQuestion::JUDGMENT) unless @session_lookup.call&.scratch
      told = {}
      look = nil
      answers = begin
        look = SystemOne::ApprovalQuestion.look(approval, session_title: @session_lookup.call&.title, entries: entries)
        client.ask(state: look.state,
                   questions: { SystemOne::ApprovalQuestion::ID => SystemOne::ApprovalQuestion.question },
                   cancel_controller: @cancel_controller.call, run_id: run_id,
                   observer: ->(**facts) { told.merge!(facts) })
      rescue LLM::RequestCancelled
        raise
      rescue StandardError => e
        # The client already turns every failure it knows into a nil; this is
        # the unexpected one. Either way the ask goes to the user.
        Samagotchi::Log.warn(:guardrails, "system_one_ask_failed", error: "#{e.class}: #{e.message}")
        nil
      end
      latency_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      p = answers && answers[SystemOne::ApprovalQuestion::ID]&.noul
      judge = AnsweredModel.told(told, configured: client.model)
      standing = ask_user || !look&.whole ? :ask : system_one_standing(client, approval, p, entries, judge: judge, targets: targets)
      message = system_one_message_approval(approval, turn, run_id) if standing == :short
      auto = standing == :auto || message&.allowed || false
      decision = system_one_decision(client, auto)

      fields = { session_id: @session_lookup.call&.id, rule: approval.rule, source: approval.source,
                 tool: approval.tool, **SystemOne::ApprovalQuestion.call_fields(approval),
                 repo_name: approval.repo_name, repo: targets&.repo, p: p,
                 threshold: Config.get("guardrails.system_one.threshold"), **judge.to_fields,
                 latency_ms: latency_ms, decision: decision, origin: "live" }
      # A call two rules ask about names only one; the others ride along so
      # each rule's record (SystemOne::Record) counts this ask.
      others = Array(other_rules).map(&:to_s).reject(&:empty?) - [approval.rule.to_s]
      fields[:other_rules] = others unless others.empty?
      fields.merge!(message.to_fields) if message
      id = log.judgment(id: run_id, **fields)
      # A judgment the log cannot hold is no judgment: the user is asked. A
      # call whose turn stopped meanwhile doesn't run (#request_approval), so
      # its saved runs don't say "auto" either.
      ran = auto && !id.nil? && !@cancelled_lookup.call
      system_one_run_facts(run_id, approval, targets, auto && !ran ? "asked" : decision)
      system_one_message_acted(message, ran) if message
      { id: id, p: p, auto: auto && !id.nil?, **(message&.to_judgment || {}) }
    rescue LLM::RequestCancelled
      raise
    rescue StandardError => e
      # The approval never fails because of System 1.
      Samagotchi::Log.warn(:guardrails, "system_one_judgment_failed", error: "#{e.class}: #{e.message}")
      nil
    end

    # The saved run's later lines: what the ask led to, and what the gates
    # say of it now, which can't be recomputed later (a rule list changes):
    # a later comparison must tell a sweep of gated asks from ungated ones.
    def system_one_run_facts(run_id, approval, targets, what)
      runs = @system_one_runs.call
      return unless run_id && runs&.on?

      rule = approval.rule.to_s
      runs.gates(run_id, rule: rule, rule_listed: system_one_rules.include?(rule),
                         self_protect_refused: SystemOne::SelfProtect.refuse?(approval, targets: targets),
                         threshold: Config.get("guardrails.system_one.threshold"))
      runs.acted(run_id, what)
    rescue StandardError => e
      Samagotchi::Log.warn(:guardrails, "system_one_run_facts_failed", error: "#{e.class}: #{e.message}")
    end

    # What the judgment line says it did: "auto" (System 1 answered for the
    # user), "asked" (on mode, the user decides), "audit" (nothing decided).
    def system_one_decision(client, auto)
      return "auto" if auto

      client.mode == "on" ? "asked" : "audit"
    end

    # An approval looked for in the user's own message: the setting then
    # ("audit" or "on"), the second question's p (nil when it got none),
    # whether it lets the call run, its run's id, whether a Stop cut it, and its turn.
    MessageApproval = Data.define(:setting, :p, :allowed, :run_id, :stopped, :turn_id) do
      # The judgment line's fields. asked_p stays when it is null: asked, no
      # answer. An allowed one names its turn: a record counts it once (Record).
      def to_fields = { **(allowed ? { via: "message", turn_id: turn_id } : {}), asked_p: p, message_approval: setting }

      def to_judgment = { **(allowed ? { via: "message", asked_p: p } : {}), **(stopped ? { stopped: true } : {}) }
    end
    private_constant :MessageApproval

    # Whether the message the owner typed for this turn asked for this very
    # call: the second question, asked only when nothing but the rule's
    # short record keeps System 1 from answering. Only of a turn the owner
    # typed on a screen (TurnOrigin#typed?), short enough to be read whole
    # (MessageApprovalQuestion.takes?), with no line after it: a later
    # one may take the request back, also one that comes during the ask.
    # Anything that fails is a no: the user is asked.
    # @return [MessageApproval, nil] nil when it wasn't asked
    def system_one_message_approval(approval, turn, allow_run_id)
      setting = Config.get("guardrails.system_one.message_approval").to_s
      return nil unless %w[audit on].include?(setting)
      return nil unless turn&.origin&.typed? && SystemOne::MessageApprovalQuestion.takes?(turn.prompt) && !@more_lines.call(turn)

      client = @system_one_message.call
      return nil if client.nil?

      # The first run's uuid under this judgment's name: it joins the two.
      run_id = allow_run_id && "#{SystemOne::MessageApprovalQuestion::JUDGMENT}/#{allow_run_id.split("/", 2).last}"
      asked = MessageApproval.new(setting: setting, p: nil, allowed: false, run_id: run_id, stopped: false, turn_id: turn.id)
      system_one_ask_message(client, approval, turn, asked)
    rescue StandardError => e
      Samagotchi::Log.warn(:guardrails, "system_one_message_failed", error: "#{e.class}: #{e.message}")
      asked
    end

    # The ask itself, and what its answer allows.
    # @return [MessageApproval]
    def system_one_ask_message(client, approval, turn, asked)
      question = SystemOne::MessageApprovalQuestion
      answers = client.ask(state: question.state(approval, session_title: @session_lookup.call&.title, message: turn.prompt),
                           questions: { question::ID => question.question },
                           cancel_controller: @cancel_controller.call, run_id: asked.run_id)
      p = answers && answers[question::ID]&.noul
      return asked if p.nil?

      enough = p.to_f >= Config.get("guardrails.system_one.message_approval_threshold").to_f
      asked.with(p: p, allowed: asked.setting == "on" && enough && !@cancelled_lookup.call && !@more_lines.call(turn))
    rescue LLM::RequestCancelled
      asked.with(stopped: true)
    end

    # What the second ask led to, on its own saved run.
    # @param ran [Boolean] whether the call runs by it
    def system_one_message_acted(message, ran)
      runs = @system_one_runs.call
      return unless message.run_id && runs&.on?

      runs.acted(message.run_id, if message.setting == "audit" then "audit"
                                 elsif message.allowed && ran then "auto"
                                 else "asked"
                                 end)
    rescue StandardError => e
      Samagotchi::Log.warn(:guardrails, "system_one_run_facts_failed", error: "#{e.class}: #{e.message}")
    end

    # A message approval whose turn stopped as its line was written: the
    # call doesn't run, so the line must not count (SystemOne::Record).
    def system_one_uncount(judgment)
      system_one_log.label(judgment[:id], "none") if judgment && judgment[:auto] && judgment[:via]
    end

    # Every gate an auto-allow must pass, in order: the mode, the rule the
    # user opted in, the never-list and chi's own files, the probability, and
    # the rule's record (the model's that answered, and this repo's for a rule
    # that goes by repo; with no model known, or no repo, that is none). Any one that fails leaves the ask to the user,
    # except a record that is only too short: the user's own message may
    # stand in for it (#system_one_message_approval). The
    # entries are the judgment log read once for this ask.
    # @param approval [Guardrails::ApprovalFacts] the ask's facts
    # @param entries [Array<Hash>] SystemOne::Log#entries
    # @param judge [AnsweredModel] the model that answered
    # @param targets [Guardrails::Targets, nil] the call's, for its env:
    # @return [Symbol] :auto (every gate passes), :short (all but a record
    #   that is only too short) or :ask
    def system_one_standing(client, approval, p, entries, judge:, targets: nil)
      return :ask unless client.mode == "on"

      rule = approval.rule.to_s
      return :ask if rule.empty?
      return :ask unless system_one_rules.include?(rule)
      return :ask if SystemOne::SelfProtect.refuse?(approval, targets: targets)

      threshold = Config.get("guardrails.system_one.threshold").to_f
      return :ask if p.nil? || p.to_f < threshold

      min_record = Config.get("guardrails.system_one.min_record").to_i
      per_repo = SystemOne::Record.per_repo?(rule)
      return :ask if per_repo && targets&.repo.nil?

      record = SystemOne::Record.new(entries, rule: rule, repo: (targets.repo if per_repo), judge: judge)
      return :auto if record.qualifies?(threshold: threshold, min_record: min_record)

      record.short?(threshold: threshold, min_record: min_record) ? :short : :ask
    rescue StandardError => e
      Samagotchi::Log.warn(:guardrails, "system_one_gate_failed", error: "#{e.class}: #{e.message}")
      :ask
    end

    # guardrails.system_one.rules: a "|"-separated string or a YAML list,
    # read with the same grammar as guardrails.small_models.
    def system_one_rules
      ModelMatch.parse(Config.get("guardrails.system_one.rules"))
    rescue StandardError
      []
    end

    # The answer to that ask, as a label on the judgment and on its saved run
    # (SystemOne::ApprovalLabel: which answers are labels, how strong).
    def system_one_label(judgment, answer, payload)
      id = judgment && judgment[:id]
      return nil if id.nil?

      label = SystemOne::ApprovalLabel.of(answer, scopes: Array(payload[:approval].scopes),
                                                  parent_may_permit: -> { parent_may_permit?(payload) })
      return nil if label.nil?

      written = system_one_log.label(id, label.value, question_id: (answer.id if answer.is_a?(Samagotchi::QuestionAnswer)))
      SystemOne::ApprovalLabel.save(@system_one_runs.call, id, label)
      written
    rescue StandardError => e
      Samagotchi::Log.warn(:guardrails, "system_one_label_failed", error: "#{e.class}: #{e.message}")
      nil
    end

    # Whether this session's parent level lets a parent allow a call at all,
    # and the ask is not one only the user may answer.
    def parent_may_permit?(payload)
      return false if payload[:user_only]

      Guardrails::ParentPolicy.for_session(@session_lookup.call).allow?("permit")
    end

    # The work tree top of the session's working_directory (the folder
    # itself outside a repo, or when it's gone), asked of +git+ (the turn's
    # GitInfo); never Dir.pwd, which is the waker's cwd for a worker whose
    # folder is gone.
    def boundary_root(git)
      dir = @session_lookup.call&.working_directory.to_s
      return nil if dir.empty?

      git.root(dir) || File.expand_path(dir)
    end

    # The rules of a bundle that needs a newer chi: the ones last loaded
    # from it, with one notice per bundle version (restart the session to
    # load the new ones). Never loaded (a chi older than the bundle it
    # starts with): none, and a required load failure, as the hook loader
    # does for a guardrail hook, so the calls aren't quietly unguarded.
    # @param manifest [InstalledBundles::Manifest]
    def too_new_bundle_rules(bundle_name, manifest, reason)
      kept = @loaded_bundle_rules[bundle_name]
      unless kept
        Log.warn(:guardrails, "bundle_rules_requires_chi", echo: "[samagotchi:guardrails] bundle #{bundle_name}: its rules are not loaded: #{reason}",
                                                           bundle: bundle_name)
        @failures.add("rules (bundle #{bundle_name})", "#{reason}; update chi (chi update) or uninstall the bundle",
                      required: true, group: :rules)
        return []
      end

      key = [bundle_name, manifest.version.to_s]
      return kept if @kept_noticed[key]

      @kept_noticed[key] = true
      Log.warn(:guardrails, "bundle_rules_kept", bundle: bundle_name, version: manifest.version.to_s,
                                                 requires_chi: manifest.requires_chi.to_s)
      @notify.call(kept_notice(bundle_name, manifest))
      kept
    end

    def kept_notice(bundle_name, manifest)
      id = @session_lookup.call&.id || "ID"
      "bundle #{bundle_name} #{manifest.version} needs chi #{manifest.requires_chi} and this session runs chi #{Samagotchi::VERSION}: " \
        "its new rules are not loaded, the ones loaded before still apply. Restart the session to load them " \
        "(chi sessions stop #{id}, then chi --resume #{id})"
    end

    # [path, mtime, size] of config.yml and every installed bundle's
    # manifest.json, kept manifest.yml (its requires_chi is read from there)
    # and guardrails/ file.
    def rules_stamp
      require_relative "installed_bundles"
      paths = [Samagotchi::ConfigFile.global_path] +
              Dir[File.join(InstalledBundles.dir, "*", "{manifest.json,manifest.yml,guardrails/*}")]
      paths.compact.sort.map do |path|
        stat = File.stat(path)
        [path, stat.mtime.to_r, stat.size]
      rescue SystemCallError
        [path]
      end
    end

    # config.yml gives no settings now (it doesn't parse, or can't be read).
    # With last good ones ConfigFile goes on with them; with none its rules
    # aren't known, and nothing is denied for that. One notice per broken
    # version of the file; at the first load nobody listens yet, so the first
    # turn says it, as it does for a load failure.
    # @param problem [Config::FileProblem]
    def broken_config(problem)
      line = if problem.kept
               "config.yml #{problem.text}. This session keeps the last good settings and guardrail rules. " \
                 "Fix the file in an editor; chi reads it again by itself"
             else
               "config.yml #{problem.text}, so none of its settings and guardrail rules are loaded. " \
                 "Fix it in an editor, then restart the session"
             end
      reason = "#{problem.text}; #{problem.kept ? "the last good settings and guardrail rules stay" : "none of it is loaded"}"
      @failures.add("config.yml", reason, required: false, group: :rules, line: line)
      return if @config_noticed == problem.version

      @config_noticed = problem.version
      Log.warn(:guardrails, "config_broken", problem: problem.detail, kept: problem.kept)
      @notify.call(line) if @rules
    end

    def load_rules
      @config_problem = ConfigFile.problem
      broken_config(@config_problem) if @config_problem
      section = Samagotchi::ConfigFile.section("guardrails")
      rules = []
      disable = []
      begin
        raise Guardrails::Rules::ParseError, "guardrails must be a mapping" unless section.nil? || section.is_a?(Hash)

        rules = Guardrails::Rules.parse(section && section["rules"], source: "config")
        disable = Guardrails::Rules.parse_disable(section && section["disable"])
      rescue Guardrails::Rules::ParseError => e
        Log.warn(:guardrails, "config_rules_invalid", echo: "[samagotchi:guardrails] config.yml guardrails rules: #{e.message}")
        @failures.add("rules in config.yml", e.message, required: true, group: :rules)
      end
      Guardrails::Rules.new(rules + bundle_rules, disable: disable,
                            enabled: Samagotchi::Config.get("guardrails.enabled") != false,
                            mode: Samagotchi::Config.get("guardrails.mode") || "auto")
    end

    # The dry-run diff of an edit/write call for its approval; a preview
    # that fails only leaves the diff out, it never denies the call.
    def approval_preview(call)
      EditPreview.for(call)
    rescue StandardError => e
      Log.warn(:guardrails, "edit_preview_failed", error: "#{e.class}: #{e.message}")
      nil
    end
  end
end
