# frozen_string_literal: true

require "uri"
require_relative "../plugin/loader"
require_relative "../plugin/tool_spec"
require_relative "../hooks"
require_relative "../question_asked"
require_relative "../commands/registry"
require_relative "../session_commands"
require_relative "../tools/builtins"
require_relative "../tools/tool_index"
require_relative "../toolkit"
require_relative "../guardrails/gate"
require_relative "../turn_context"
require_relative "../bundle_manifest"
require_relative "../memory_bundle/source"
require_relative "../session_setup"
require_relative "sandbox"
require_relative "recorder"
require_relative "host"
require_relative "sessions"
require_relative "fake_http"
require_relative "verdict"
require_relative "recording_api"

module Samagotchi
  module Testing
    # A hook (a plugin's chi.on block) raised while the kit
    # fired it: chi would log it and go on, a test fails with it.
    class HookFailed < StandardError
      # @return [Hooks::Failure]
      attr_reader :failure
      # @return [Array<Hooks::Failure>]
      attr_reader :failures

      def initialize(failures)
        @failures = failures.dup.freeze
        @failure = @failures.first
        super(@failures.map do |failure|
          error = failure.error
          "#{failure.hook} raised on #{failure.event}: #{error.class}: #{error.message}"
        end.join("; "))
        set_backtrace(@failure.error.backtrace) if @failure.error.backtrace
      end

      def cause = @failure.error
    end

    # A chi.init the plugin registered: its arguments and block.
    Init = Data.define(:label, :plugin_label, :provides_tools, :quiet, :timeout, :failed, :block)
    # A chi.replace_tools set, staged as chi stages it for the turn thread.
    StagedTools = Data.define(:specs, :context)
    # What Bundle#after_turn's hooks made of the answer, as chi stores it:
    # +shown+ the text a UI shows (nil: as the model wrote it), +refs+ its refs.
    Answer = Data.define(:shown, :refs)
    # What Bundle#toolkit_tools finds: the tool names a turn declares, and
    # the ones the toolkit leaves out (its prompt may name them).
    ToolkitTools = Data.define(:declared, :left_out)

    # One bundle loaded for a test through chi's own seams: its plugin
    # through Plugin::Loader.register_file (Plugin::Api, a real
    # Plugin::Context), into real registries (commands
    # and tools with chi's built-ins in them, so a name clash fails as in
    # chi). Only the edges are recorded: the Host and hook Runtime
    # (Recorder), ctx.sessions (Testing::Sessions), chi.init tasks and
    # staged tool sets. No sha256 or requires_chi check: it loads the
    # source as it is.
    #
    #   bundle = Samagotchi::Testing::Bundle.load("path/to/bundle", settings: { "every" => 3 })
    #   bundle.fire(:after_turn, status: "completed")
    #   bundle.command("/checkin stop")
    #   bundle.tool_call({ name: "execute", content: "ls" })   # → Verdict
    #   bundle.notices, bundle.cards, bundle.steers …
    #   bundle.shutdown
    #
    # A hook that raises while #fire, #tool_call, #command or #tool runs
    # raises HookFailed after the call (chi would log it and go on);
    # #lenient collects them in #errors instead.
    class Bundle
      SHIPPED_DIR = MemoryBundle::SourceNormalizer::SHIPPED_DIR

      class << self
        # @param dir [String] the bundle's folder (its manifest.yml)
        # @param settings [Hash] config.yml `bundles: <name>:`
        # @param host [Hash] session values (Recorder::DEFAULTS' keys)
        # @param session_settings [Hash] the session's own values for the
        #   bundle (chi --set), keys its manifest lists in session_settings:;
        #   ctx.settings lays them over +settings+ (Plugin::Context#settings),
        #   initialize(settings) doesn't see them
        # @param sandbox [Sandbox, nil] default Sandbox.current, else one of
        #   its own, left at #shutdown
        # @return [Bundle]
        def load(dir, settings: {}, host: {}, session_settings: {}, sandbox: nil)
          new(dir, settings: settings, host: host, session_settings: session_settings, sandbox: sandbox).tap(&:load!)
        end

        # A bundle chi ships (lib/samagotchi/bundles/<name>), as #load.
        def shipped(name, **) = load(File.join(SHIPPED_DIR, name.to_s), **)

        # Registries as an Engine's start: chi's built-in commands and
        # tools, empty services, toolkits, tool index, peer registry and
        # audiences;
        # +fields+ set the rest (hooks:, context_for:, init: ...) or replace
        # these. Bundle#build_registries and Install's load both start here.
        # @api private
        # @return [Plugin::Registries]
        def registries(**fields)
          # Here, not at the kit's load: the kit stays under its file budget
          # (spec/samagotchi/testing/sandbox_spec.rb).
          require_relative "../peer_registry"
          require_relative "../bridge/audience_contract"
          Plugin::Registries.new(
            commands: SessionCommandCatalog.register_builtins(Commands::Registry.new), tools: Tools::Builtins.registry,
            services: Plugin::Services.new, stage_tools: ->(*) {}, toolkits: Toolkit::PluginKits.new, tool_index: Tools::ToolIndex.new,
            peer_registry: PeerRegistry.new, prompt_sections: Plugin::PromptSections.new,
            judgments: SystemOne::Judgments.new, audiences: Bridge::AudienceContract::Declared.new, **fields
          )
        end
      end

      # @return [String] the bundle's name (manifest.yml)
      attr_reader :name
      # @return [BundleManifest]
      attr_reader :manifest
      # @return [Plugin::Registries]
      attr_reader :registries
      # @return [Recorder]
      attr_reader :recorder
      # @return [Sessions] ctx.sessions
      attr_reader :sessions
      # @return [FakeHttp] what answers ctx.http (stub, requests, unmatched)
      attr_reader :http
      # @return [Sandbox]
      attr_reader :sandbox
      # @return [Plugin::Api, nil] the plugin's committed Api (nil without one)
      attr_reader :api
      # @return [Object, nil] the plugin's instance (the object #register ran
      #   on), for specs of its own methods
      attr_reader :plugin
      # @return [Module, nil] the module the plugin was evaluated in
      #   (bundle.namespace::ThinkingWatch)
      attr_reader :namespace
      # @return [Array<Init>]
      attr_reader :inits
      # @return [Array<StagedTools>]
      attr_reader :staged_tools
      # @return [Array<Hooks::Failure>] what raised under #lenient
      attr_reader :errors
      # @return [Integer] how often chi was told the tools changed
      attr_reader :tools_changes
      # @return [Integer] how often chi was told the prompt sections changed
      #   (chi.prompt_changed!)
      attr_reader :prompt_changes

      def initialize(dir, settings: {}, host: {}, session_settings: {}, sandbox: nil)
        @dir = File.expand_path(dir)
        @manifest = BundleManifest.read(dir: @dir)
        @name = @manifest.name
        @settings = stringify(settings || {})
        @session_moves = 1
        own = session_settings.nil? || session_settings.empty? ? {} : { setup: setup_with(session_settings, host[:setup]) }
        @own_sandbox = sandbox.nil? && Sandbox.current.nil?
        # With no active sandbox, this one saves ENV at construction and
        # restores that copy at shutdown; don't lazily build it inside a block
        # that sets ENV for one example (your own helper, or ClimateControl).
        @sandbox = sandbox || Sandbox.current || Sandbox.enter
        build(host, own)
      rescue Exception # rubocop:disable Lint/RescueException -- leave the sandbox it entered, whatever failed
        @sandbox.leave if @own_sandbox && @sandbox
        raise
      end

      def build(host, own)
        @recorder = Recorder.new(cwd: @sandbox.work_dir, **host, **own)
        @sessions = Sessions.new
        @http = FakeHttp.new
        @inits = []
        @staged_tools = []
        @errors = []
        @lenient = false
        @tools_changes = 0
        @prompt_changes = 0
        @contexts = {}
        @registries = build_registries
      end
      private :build

      # @api private (Bundle.load)
      def load!
        if (plugin = @manifest.plugin)
          parts = part_paths
          @namespace = Plugin::Loader.fresh_namespace(@name)
          @api = Plugin::Loader.register_file(@name, File.join(@dir, plugin[:file]), @registries, settings: @settings,
                                                                                                  namespace: @namespace, parts: parts,
                                                                                                  api_class: RecordingApi) do |built|
            @plugin = built
          end
        end
        self
      rescue Exception # rubocop:disable Lint/RescueException -- leave the sandbox it entered, whatever failed
        shutdown
        raise
      end

      # The manifest's plugin parts in the source, in load order.
      # @raise [ArgumentError] one the manifest names that isn't there
      def part_paths
        @manifest.plugin_parts.keys.map do |part|
          path = File.join(@dir, part)
          raise ArgumentError, "#{@name}: #{BundleManifest.missing_part(part)}" unless File.file?(path)

          path
        end
      end
      private :part_paths

      # ── Firing ──────────────────────────────────────────────────────────

      # Fire hook +event+ through the registry, as chi's fire sites do: the
      # event is {type: event, **fields} (a fire site's own keys, such as
      # after_turn's present:/refs:, come from +fields+), with the runtime
      # helpers added. Returns the event after the hooks. +fields+ may leave
      # keys out; an event chi doesn't know takes any.
      # @return [Hash]
      # @raise [ArgumentError] a key chi never sends in that event, or a value
      #   of a kind it never sends there (Hooks::Payloads::VALUES)
      def fire(event, **fields)
        known_keys!(event.to_sym, fields)
        known_values!(event.to_sym, fields)
        payload = { type: event.to_sym, **fields }
        failing { hooks.fire(event.to_sym, payload) }
        payload
      end

      def known_keys!(event, fields)
        keys = Hooks::Payloads.keys(event) or return
        unknown = fields.keys - keys - Hooks::Payloads::RUNTIME - [:type]
        return if unknown.empty?

        raise ArgumentError, "#{event} has no #{unknown.map(&:inspect).join(", ")}; chi sends #{keys.join(", ")}"
      end
      private :known_keys!

      def known_values!(event, fields)
        wrong = Hooks::Payloads.wrong_values(event, fields)
        raise ArgumentError, wrong.join("; ") unless wrong.empty?
      end
      private :known_values!

      # Fire :after_turn as a finished turn does, with chi's own
      # event[:present] and event[:refs] on the conversation's last message
      # (AnswerDisplay, AnswerRefs: their checks and caps; a file ref under
      # +cwd+, default the session's folder). #fire leaves both out.
      # @param messages [Array<Hash>] the conversation, the answer last
      # @return [Answer]
      # @raise [ArgumentError] as #fire's
      def after_turn(messages, status: "completed", cwd: nil)
        known_values!(:after_turn, { status: status, messages: messages })
        # Here, not at the kit's load (sandbox_spec's file budget).
        require_relative "../answer_display"
        display = AnswerDisplay.new(messages)
        refs = AnswerRefs.new(messages, cwd: cwd || @recorder[:cwd])
        answer = display.target && display.target[:content]
        event = Hooks::Payloads.after_turn(status: status, messages: messages, answer: answer, present: display, refs: refs)
        failing { hooks.fire(:after_turn, event) }
        refs.close!
        Answer.new(shown: display.changed? ? display.text : nil, refs: refs.to_a)
      end

      # Fire :question_asked as chi's two seams do (QuestionAsked.fire): a
      # question (+kind+ "question") or an approval ("approval") asked by a
      # step whose text is +text+, with the question's +question+ fields.
      # The hooks' refs are checked as chi checks them (the question caps,
      # file refs under +cwd+, default the session's folder).
      # @return [Array<Hash>] the refs the step and its pending question
      #   get, as stored; [] for none
      def question_asked(text, kind: "question", question: {}, cwd: nil)
        step = { role: "model", content: text.to_s }
        fields = failing do
          QuestionAsked.fire(hooks: hooks, conversation: [step], kind: kind.to_s, fields: question.to_h,
                             cwd: cwd || @recorder[:cwd])
        end
        Array(fields[:refs])
      end

      # Build the before_tool_call payload from the real Gate, without firing
      # this bundle's hooks.
      # @param call [Hash] the parsed tool call
      # @param iteration [Integer]
      # @param params [String] the call's one-line preview
      # @param context [Guardrails::Context, nil]
      # @param verdict [Verdict, nil]
      # @return [Hash]
      def before_tool_call_event(call, params:, iteration: 1, context: nil, verdict: nil)
        context ||= Guardrails::Context.new(cwd: @recorder[:cwd], session_id: @recorder[:session_id],
                                            interface: @recorder[:frontend])
        dispatched = nil
        capture = Hooks::Registry.new
        capture.register(:before_tool_call) { |event| dispatched = event.dup }
        gate = Guardrails::Gate.new(hooks: capture, tools: tools, context_for: ->(_turn) { context })
        gate.evaluate(call, context: TurnContext.none, iteration: iteration, params: params,
                            verdict: verdict || Verdict.new(call: call))
        raise ArgumentError, "guardrails did not dispatch a before_tool_call event for #{call[:name].inspect}" unless dispatched

        dispatched.slice(:type, *Hooks::Payloads.keys(:before_tool_call))
      end

      # One tool call through a real Guardrails::Gate: the before_tool_call
      # hooks vote on a Testing::Verdict (pass +verdict+ to start from one,
      # another voter's deny in it), then the bundle's own guardrails/*.yml
      # rules (in config.yml's guardrails.mode), with the context and targets
      # the Gate computes for the call (cwd: the session's by default).
      # @param call [Hash] the parsed call ({name:, content:/path:/args:})
      # @param context [Guardrails::Context, nil]
      # @return [Verdict]
      def tool_call(call, params: nil, cwd: nil, context: nil, verdict: nil, iteration: 1)
        context ||= Guardrails::Context.new(cwd: cwd || @recorder[:cwd], session_id: @recorder[:session_id],
                                            interface: @recorder[:frontend])
        gate = Guardrails::Gate.new(hooks: hooks, tools: tools, context_for: ->(_turn) { context },
                                    checks_for: ->(_turn) { [guardrail_rules].compact })
        verdict ||= Verdict.new(call: call)
        params ||= "#{call[:name]} #{call[:content] || call[:path]}".strip
        failing { gate.evaluate(call, context: TurnContext.none, iteration: iteration, params: params, verdict: verdict) }
      end

      # The bundle's guardrails/*.yml, read as chi reads an installed
      # bundle's (GuardrailWiring#bundle_rules).
      # @return [Guardrails::Rules, nil] nil without any
      # @raise [Guardrails::Rules::ParseError] a file chi would refuse
      def guardrail_rules
        files = Dir.glob(File.join(@dir, "guardrails", "*.yml"))
        return if files.empty?

        require_relative "../guardrails/rules"
        rules = files.sort.flat_map do |file|
          doc = YAML.safe_load_file(file)
          raise Guardrails::Rules::ParseError, "#{file}: expected a mapping with rules:" unless doc.is_a?(Hash)

          Guardrails::Rules.parse(doc["rules"], source: "bundle #{@name}")
        end
        Guardrails::Rules.new(rules, mode: Config.get("guardrails.mode") || "auto")
      end
      private :guardrail_rules

      # Run a command line ("/name args") as chi does: the first matching
      # command, given the text after its name. Returns the handler's value
      # (a raise propagates: chi would show it as an error result).
      # @param confirm [Boolean] sent by a person at a web tab or a TUI, who
      #   can answer ctx.cache_confirm (false: chi send, a delegate); a line
      #   with --yes never asks, as in chi
      # @param user_typed [Boolean] typed by a person at a UI (ctx.user_typed?;
      #   false: chi send, a tool call, a delegate)
      # @param values [Hash, nil] a params: command's fields sent by name (a
      #   form's), with +line+ the name alone. A params: command gets its
      #   values as chi makes them (Commands::Params#values, from the line's
      #   words or these); a bad one raises Commands::Params::Invalid, whose
      #   message chi shows after the name ("/share: cap: a number").
      # A private command's ctx.reply comes back as the Plugin::Reply chi
      # sends its asker (#to_wire is what a screen gets; its readers: rows,
      # actions, secret…); a public command's reply raises
      # Plugin::CommandError, as chi answers it.
      def command(line, confirm: false, user_typed: false, values: nil)
        entry = commands.lookup(line)
        raise ArgumentError, "no command matches #{line.inspect}" unless entry
        raise ArgumentError, "#{entry.name} is chi's own command, not the bundle's" if entry.source == "core"

        args, asking = SessionCommands.bundle_args(entry, line.to_s.strip, values, confirm)
        value = failing { UserTyped.as(user_typed) { CacheConfirm.asking(asking) { Plugin.private_command(entry.private_command) { entry.handler.call(args) } } } }
        Plugin.command_value(entry, value)
      end

      # Call a registered tool as chi's dispatch does: its handler gets the
      # call ({name:, args:}), types the args by the tool's schema
      # (ToolSpec.args_of) and returns the text the model reads.
      # @return [String]
      def tool(name, args = {})
        entry = tools[name.to_s]
        raise ArgumentError, "no tool #{name}" unless entry

        result = nil
        found = Samagotchi::ToolFound.collect { result = failing { entry.handler.call({ name: name.to_s, args: stringify(args) }, nil) } }
        @found = found
        result
      end

      # The raw entries recorded by the most recent #tool call.
      def found = @found || []

      # Install this bundle's dir into its sandbox as chi does and load the
      # installed copy with chi's loaders (Install.run, with its settings):
      # what a test of the installed bundle needs (its scripts, context
      # providers), and the install warnings and load failures.
      # @return [Install::Result]
      def install(force: false) = Install.run(@dir, settings: @settings, sandbox: @sandbox, force: force)

      # Run the chi.init blocks in order, as chi's init tasks do.
      # @return [Array] their results
      def run_inits = failing { @inits.map { |init| init.block.call } }

      # Apply the staged chi.replace_tools sets, as chi does before a turn
      # (ToolSpec.apply). @return [Boolean] whether the tools changed
      def apply_staged_tools!
        sets = @staged_tools.dup
        @staged_tools.clear
        sets.map { |set| Plugin::ToolSpec.apply(tools, @name, set.specs, set.context)[:changed] }.any?
      end

      # Collect what raises in the block's fires in #errors instead of
      # raising HookFailed.
      def lenient
        was = @lenient
        @lenient = true
        yield
      ensure
        @lenient = was
      end

      # ── What it registered ─────────────────────────────────────────────

      # @return [Commands::Registry] chi's built-ins and the bundle's
      def commands = @registries.commands
      # @return [Tools::Registry] chi's built-ins and the bundle's
      def tools = @registries.tools
      # @return [Hooks::Registry]
      def hooks = @registries.hooks
      # @return [Array<Toolkit::Kit>]
      def toolkits = @registries.toolkits.to_a

      # What a session on toolkit +name+ (chi's, or one the bundle declares)
      # sees of chi's and the bundle's tools; +add+: the session's own on top
      # (--tool), or what another bundle's kit adds.
      # @raise [ArgumentError] no such toolkit
      # @return [ToolkitTools]
      def toolkit_tools(name, add: [])
        # Here, not at the kit's load (sandbox_spec's file budget).
        require_relative "../tools/tool_surface"
        toolkit = Toolkit.new(name: name, add: add).resolve(Toolkit.kits(plugins: toolkits))
        raise ArgumentError, toolkit.fallback if toolkit.fallback

        surface = Tools::ToolSurface.for(tools, toolkit: toolkit)
        ToolkitTools.new(declared: surface.declared_names, left_out: surface.left_out.keys | surface.removed | surface.stranded)
      end

      # @return [Tools::ToolIndex]
      def tool_index = @registries.tool_index
      # @return [PeerRegistry] the peers it declared (chi.peer)
      def peer_registry = @registries.peer_registry

      # The prompt sections as chi's next prompt build runs them, for the
      # session now (its id: a failure keeps that session's last good text).
      # @return [Array<Plugin::PromptSections::Built>]
      def prompt_sections = @registries.prompt_sections.render(@recorder[:session_id])

      # The text they add to the system prompt, as chi puts it there; nil
      # with none.
      # @return [String, nil]
      def prompt_text = Plugin::PromptSections.text(prompt_sections)

      # The ```chi-ui blocks in +text+ (default: the prompt sections' text),
      # each read as chi web reads it before it draws it.
      # @return [Array<InlineWidgets::Result>] #ok?, #error, #lenient?, #type, #data
      def widgets(text = prompt_text)
        # Here, not at the kit's load (sandbox_spec's file budget).
        require_relative "../inline_widgets"
        text.to_s.scan(/^```#{InlineWidgets::LANG}\n(.*?)^```$/m).map { |source,| InlineWidgets.parse(source) }
      end

      # The bundle's own command entries.
      def bundle_commands = commands.entries.select { |entry| entry.source == @name }
      # The bundle's own tool entries.
      def bundle_tools = tools.by_source(@name)
      # Its hooks for +event+ as [bundle, hook_name, priority], fire order.
      def hook_names(event) = hooks.bundle_hook_names(event.to_sym)
      # The annotations its commands carry.
      def annotations = bundle_commands.flat_map(&:annotations)

      # The chi.* calls #register made, in order, as made (RecordingApi).
      # @return [Array<Declaration>]
      def declarations = @api ? @api.declarations : []

      # The plugin's ctx (a real Plugin::Context; nil without a plugin).
      def ctx = @contexts.values.first

      # ── Recorders ──────────────────────────────────────────────────────

      def notices = @recorder.notices
      def cards = @recorder.cards
      # What ctx.secrets holds now ({"name" => "value"}); seed it with
      # bundle.set(secrets: {...}).
      def secrets = @recorder.secrets.to_h
      # The bundle's chips now (ctx.chips), by name, as stored: {"label",
      # "state", "dot", "title", "at", "body", "actions", "set_at"}.
      def chips = @recorder.chips.all[@name] || {}
      # How many chip changes were written (the same chip again writes none).
      def chip_writes = @recorder.chips.writes
      # The words of the bundle's view: panels now (ctx.panels), by name, as
      # stored: {"label", "title", "dot", "dot_until", "state", "rev", "set_at"}.
      def panel_words = @recorder.panels.all[@name] || {}

      # The manifest's panels (panels:, Panels::Panel) a role sees, as chi
      # web serves them: Panels.visible over Web::Roles.holds? (+seen_by+
      # :owner or :participant). Web::Roles loads here, not with the kit
      # (sandbox_spec's file budget).
      # @return [Array<Panels::Panel>]
      def panels(seen_by:)
        require_relative "../web/roles"
        Panels.visible(@manifest.panels, holds: ->(name) { Web::Roles.holds?(seen_by, name) })
      end

      # The manifest's buttons on an answer (message_actions:), as chi web
      # draws them. Their command runs with #command: "/btw about <turn id>\n<text>".
      # @return [Array<MessageActions::Action>]
      def message_actions = @manifest.message_actions

      # What +role+ (:participant) sees through the audience this bundle
      # declared for it (chi.audience): a Testing::Audience (#sees, #probe)
      # with core's input filter and stages around the bundle's projector.
      # Loaded here, not with the kit (sandbox_spec's file budget).
      # @raise [ArgumentError] no role of that name, or the bundle declared
      #   no audience for it
      # @return [Testing::Audience]
      def audience(role, **)
        require_relative "audience"
        name = Web::AudienceRef::BY_ROLE[role.to_s] or raise ArgumentError, "no role #{role} reads an audience"
        declaration = @registries.audiences&.fetch(name) or raise ArgumentError, "#{@name} declares no #{name} audience"

        Audience.new(declaration, **)
      end

      # Every ctx.sign_in flow, oldest first (Plugin::SignIn: #title,
      # #address the block built, #redirect_uri, #card_id, #outcome). The kit
      # opens no port.
      def sign_ins = @recorder.sign_ins

      # The newest sign-in's callback arrives with +params+ (the query the
      # browser would bring: {"code" => "c1", "state" => "…"}). A state that
      # isn't the address's is ignored, as chi ignores it.
      # @return [Boolean] whether it settled the flow :done
      def complete_sign_in(params)
        newest_sign_in.offer(URI.encode_www_form(params.to_h { |key, value| [key.to_s, value.to_s] }))
      end

      # The newest sign-in ends as +outcome+ (:timed_out, :cancelled,
      # :stopped) with no callback: its card is replaced as chi does.
      def fail_sign_in(outcome = :timed_out)
        newest_sign_in.end_as(outcome)
      end

      def steers = @recorder.steers
      # Every stop_turn and stop_generation, in order (Stop#kind).
      def stops = @recorder.stops
      def turn_stops = @recorder.turn_stops
      def generation_stops = @recorder.generation_stops
      def questions = @recorder.questions
      def model_requests = @recorder.model_requests
      def toolkit_uses = @recorder.toolkit_uses
      # Every ctx.load_tools call (ToolLoad: names, bundle).
      def tool_loads = @recorder.tool_loads
      # Queue ask_model answers: a String, an exception, or a callable.
      def model_answers = @recorder.model_answers

      # ctx.judge and ctx.judge_later's System 1, on a FakeBackend: what it
      # answers, and the asks, runs and labels it saw (Testing::Judgments).
      # @return [Judgments]
      def judgments = @recorder.judgments.scoped(@name)

      # ctx.conversation's list as it is now (bundle.set(conversation: …) seeds it).
      def conversation = @recorder[:conversation]
      # The cards ctx.conversation asked (Guardrails::Verdict: rule, reason).
      def edit_asks = @recorder.edit_asks
      # Queue the cards' answers: :allow, anything else a Deny (none: a Deny).
      def edit_answers = @recorder.edit_answers

      # Queue ask_user answers ({selected:, freeform:, selected_indices:},
      # or a callable given the HookQuestion).
      def answer(*answers)
        @recorder.answers.concat(answers)
        self
      end

      # Change the session's values (cwd:, messages:, running: …).
      # +session_settings+ changes the session's own values for the bundle
      # (as Bundle.load's) and moves it to a new session id
      # ("test-session-2", or the session_id: given beside it): chi never
      # changes them within a session, and ctx.settings is built once per
      # session id.
      def set(session_settings: nil, **values)
        unless session_settings.nil?
          values[:setup] = setup_with(session_settings, @recorder[:setup])
          values[:session_id] ||= "#{@recorder[:session_id] || "test-session"}-#{@session_moves += 1}"
        end
        @recorder.set(**values)
        self
      end

      # The session's own context sources, as ctx.context.attach stored them
      # (ctx.context.list, but with the command, who added it and its title).
      # @return [Array<ContextSources::Source>] by name
      def context_sources
        require_relative "../context_sources"
        ContextSources.session_location(own_session_id, state_dir: own_state_dir).sources
      end

      # ── A peer's side (PeerMailbox, as `chi peer` writes it) ──────────

      # Pair peer +name+ with the session (+session_id+, default the
      # session now), as `chi peer pair NAME ID --address ADDR` does:
      # ctx.peers.link reads it. +address+ nil: answers only.
      # @return [PeerMailbox::PeerLink]
      def pair_peer(name, address:, from: nil, session_id: nil)
        require_relative "../peer_mailbox"
        PeerMailbox.pair(session_id || own_session_id, name.to_s, address: address, from: from,
                                                                   state_dir: own_state_dir)
      end

      # End the pairing, as `chi peer unpair` does (the messages stay).
      def unpair_peer(name, session_id: nil)
        require_relative "../peer_mailbox"
        PeerMailbox.unpair(session_id || own_session_id, name.to_s, state_dir: own_state_dir)
      end

      # A session of peer +name+ open on this machine, as `chi peer announce`
      # lists it: ctx.peers.here (of the session's project) or .elsewhere
      # read it while +pid+ lives and a socket +address+ is there.
      # @param session [String] the peer's own session id
      # @param at [Time] when it started
      # @return [PeerPresence::PeerHere]
      def announce_peer(name, session:, address:, cwd: nil, pid: Process.pid, at: Time.now)
        require_relative "../peer_presence"
        cwd ||= @recorder[:cwd]
        entry = PeerPresence::PeerHere.new(peer: name.to_s, session: session, address: address, cwd: cwd,
                                           project: MemoryPaths.project_key(cwd), pid: pid, at: at.utc.iso8601)
        PeerPresence.announce!(entry, state_dir: own_state_dir)
        entry
      end

      # A message from peer +name+ in the session's mailbox, as `chi peer
      # say` writes it (no worker takes it here): ctx.peers.message reads it.
      # @return [PeerMailbox::PeerMessage]
      def peer_says(name, text, summary: nil, wake: true, re: nil, session_id: nil)
        require_relative "../peer_mailbox"
        PeerMailbox.post(session_id || own_session_id, name.to_s, text: text, summary: summary, wake: wake, re: re,
                                                                   state_dir: own_state_dir)
      end

      def own_session_id = @recorder[:session_id] || raise(ArgumentError, "the session has no id: set(session_id: …)")
      private :own_session_id

      def own_state_dir = @recorder[:state_dir] || Session.default_state_dir
      private :own_state_dir

      def newest_sign_in
        sign_ins.last or raise ArgumentError, "no ctx.sign_in was started"
      end
      private :newest_sign_in

      # Stop the plugin's services and its waiting sign-ins; leave the
      # sandbox it entered.
      def shutdown
        # As a worker leaving does: a waiting sign-in ends :stopped (its
        # waiting thread goes on).
        sign_ins.each(&:stop)
        @registries&.services&.stop_all
        return unless @own_sandbox

        @own_sandbox = false
        @sandbox.leave
      end

      private

      def build_registries
        toolkits = []
        host = Host.build(@recorder, toolkits: -> { Toolkit::BUILTIN_KITS.keys + toolkits.map(&:name) },
                                     tool_names: -> { @registries.tools.names }, commands: -> { @registries.commands },
                                     panel_names: ->(_bundle) { @manifest.panels.select { |panel| panel.slot == "session_bar" }.map(&:name) })
        Bundle.registries(
          hooks: Hooks::Registry.new.tap { |registry| registry.runtime = Runtime.build(@recorder) },
          context_for: lambda { |bundle, settings, label, reload: nil|
            @contexts[label] = Plugin::Context.new(bundle: bundle, label: label, settings: settings, host: host,
                                                   env: ENV, sessions: @sessions, http_transport: @http.wire, reload: reload)
          },
          tools_changed: -> { @tools_changes += 1 },
          prompt_changed: -> { @prompt_changes += 1 },
          stage_tools: ->(_bundle, specs, context) { @staged_tools << StagedTools.new(specs: specs, context: context) },
          init: lambda { |_bundle, label, plugin_label, provides_tools:, quiet:, timeout:, failed: nil, &block|
            @inits << Init.new(label: label, plugin_label: plugin_label, provides_tools: provides_tools, quiet: quiet,
                               timeout: timeout, failed: failed, block: block)
          },
          toolkits: toolkits,
          judgments: @recorder.judgments.layer
        )
      end

      # Run the block catching the hooks that raise in it.
      def failing(&)
        failures = []
        result = Hooks.capture_failures(failures, &)
        if @lenient
          @errors.concat(failures)
        elsif failures.any?
          raise HookFailed, failures
        end
        result
      end

      # +setup+ (the recorder's, nil for none) with +session_settings+ as
      # this bundle's own values, checked against the manifest's
      # session_settings: (keys and types) as chi --set checks them.
      # @raise [ArgumentError] a key the manifest doesn't list, or a value
      #   of another type than it gives the key
      def setup_with(session_settings, setup)
        values = { @name => stringify(session_settings) }
        SessionConfig.check!(values, bundles: { @name => @manifest.session_settings },
                                             types: { @name => @manifest.session_setting_types }, flag: "session_settings")
        setup ||= SessionSetup.new
        setup.with(settings: setup.settings.with(bundles: values))
      end

      def stringify(value) = Sandbox.stringify(value)
    end
  end
end
