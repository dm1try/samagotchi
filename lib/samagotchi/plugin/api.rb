# frozen_string_literal: true

require_relative "../toolkit"
require_relative "../log"
require_relative "../hooks/registry"
require_relative "../commands/registry"
require_relative "../system_one/judgments"
require_relative "service"
require_relative "tool_result"
require_relative "tool_spec"
require_relative "prompt_sections"

module Samagotchi
  module Plugin
    class ReloadRefused < StandardError; end

    ReloadChange = Data.define(:to, :form, :by)
    ReloadFacts = Data.define(:from, :form, :by)

    # What a plugin's #register(chi) gets (docs/plugins.md). Each call
    # stages a registration and checks it; Loader commits them all once
    # #register returns, so a plugin that raises halfway adds nothing.
    class Api
      class EagerServiceStartFailed < StandardError
        attr_reader :service

        def initialize(service, error)
          @service = service
          super(error.message)
        end
      end

      COMMAND_NAME = %r{\A/[a-z][a-z0-9_-]{0,31}\z}
      ANNOTATION_LABEL_MAX = 40
      ANNOTATIONS_MAX = 5

      # The first chi release with each call a plugin may make (from git:
      # the first release tag holding it), for `chi bundle check`'s
      # requires-chi-floor: a bundle whose requires_chi admits an older chi.
      # A call not listed gets no floor check: it is in the first tag (v0.2.0:
      # chi.command/tool/on/service/init, ctx.settings, ctx.sessions,
      # ctx.ask_model, ctx.notify, ctx.card, ctx.messages…). A member of
      # one (ctx.sessions.children) is listed when it came later; fork, send
      # and read are in v0.2.0. A call has no "?", "!" or "=" here (API_CALL
      # drops it). A keyword added later is "call(keyword:)", the call as the
      # plugin writes it, its "?" too (ApiCalls#keywords: `ctx.sessions.send(…,
      # delivery:)` is seen, a `sessions = ctx.sessions` alias isn't).
      # api_since_spec fails on a new name of the API list with no entry.
      # Events aren't listed: chi.on takes any symbol and an older chi never
      # fires one it doesn't know (harmless; chi bundle check warns on it).
      # A page script's calls (docs/pages.md) start with "page.", from the
      # page on (BundleCommand::PageCalls#names): `page`, `ui` and
      # runtime.schedules are as old as the manifest's pages:, so not listed.
      SINCE = {
        "ctx.steer" => "0.3.0", "ctx.stop_turn" => "0.3.0", "ctx.stop_generation" => "0.6.0",
        "Samagotchi::AtomicFile" => "0.8.0", "ctx.model" => "0.17.0", "ctx.model_key" => "0.17.0",
        "ctx.context" => "0.32.0", "ctx.delegate" => "0.32.0", "ctx.scratch" => "0.32.0",
        "fallback_for:" => "0.35.0", "ctx.fork" => "0.45.0", "ctx.frontend" => "0.49.0",
        "ctx.prompt_files" => "0.60.0", "chi.annotation" => "0.66.0", "chi.toolkit" => "0.66.0",
        "ctx.use_toolkit" => "0.66.0", "ctx.toolkit" => "0.66.0", "ctx.declared_tools" => "0.66.0",
        "chi.tool_source" => "0.67.0", "ctx.http" => "0.80.0",
        "ctx.cost" => "0.83.0", "ctx.sessions.children" => "0.34.0", "ctx.load_tools" => "0.99.0",
        "ctx.usage" => "0.100.0", "ctx.sessions.stop" => "0.34.0", "ctx.turn_author" => "0.106.0",
        "ctx.sessions.send(delivery:)" => "0.64.0",
        "chi.tool(refs:)" => "0.62.0", "chi.toolkit(prompt:)" => "0.72.0", "ctx.ask_model(model:)" => "0.80.0", "chi.toolkit(groups:)" => "0.121.0",
        "chi.prompt_section" => "0.132.0", "chi.prompt_changed" => "0.132.0", "ctx.cache_confirm" => "0.132.0",
        "ctx.model_names" => "0.132.0", "chi.judgment" => "0.142.0", "ctx.judge" => "0.142.0",
        "ctx.judge_later" => "0.142.0", "ctx.judgments" => "0.142.0",
        "ctx.context.decline" => "0.43.0", "ctx.context.declined?(url:)" => "0.43.0", "ctx.context.attach(force:)" => "0.43.0",
        "ctx.ask_user(effects:)" => "0.86.0", "chi.toolkit(description:)" => "0.122.0",
        "ctx.context.propose" => "0.140.0", "ctx.context.candidates" => "0.140.0", "ctx.context.withdraw" => "0.140.0",
        "ctx.continues" => "0.141.0", "ctx.context.left_behind" => "0.141.0", "ctx.context.attach(movable:)" => "0.141.0",
        "ctx.session_dir" => "0.143.0", "ctx.session_dir(create:)" => "0.144.0",
        "ctx.objectives" => "0.149.0", "ctx.turn_running" => "0.149.0",
        "ctx.last_answer" => "0.154.0",
        "chi.on(on_error:)" => "0.157.0",
        "ctx.http.stream" => "0.183.0",
        "ctx.session_state_dir" => "0.179.0",
        "ctx.tool_id" => "0.181.0",
        "ctx.cancel_controller" => "0.183.0",
        "ctx.secrets" => "0.183.0",
        "ctx.sign_in" => "0.183.0",
        "ctx.card(between_turns:)" => "0.183.0",
        "chi.peer" => "0.188.0",
        "ctx.peers" => "0.188.0",
        "ctx.turn_interactive" => "0.193.0",
        "ctx.card(rows:)" => "0.194.0",
        "ctx.peers.pair" => "0.194.0",
        "ctx.peers.unpair" => "0.194.0",
        "ctx.peers.here" => "0.194.0",
        "ctx.peers.wait" => "0.194.0",
        "ctx.peers.waiting" => "0.194.0",
        "ctx.peers.claim" => "0.194.0",
        "ctx.peers.claimed" => "0.194.0",
        "ctx.peers.release" => "0.194.0",
        "ctx.peers.stop_waiting" => "0.194.0",
        "ctx.panes" => "0.194.0",
        "ctx.user_typed" => "0.194.0",
        "chi.tool(declare:)" => "0.195.0",
        "ctx.project" => "0.195.0",
        "ctx.sessions.list" => "0.195.0",
        "ctx.sessions.present_ids" => "0.195.0",
        "ctx.context.snapshots" => "0.195.0",
        "ctx.panes.open(in:)" => "0.195.0",
        "ctx.peers.wait(app:)" => "0.196.0",
        "ctx.speaker" => "0.196.0",
        "ctx.chips" => "0.196.0",
        "ctx.sessions.waiting_schedules" => "0.201.0",
        "chi.tool(privilege:)" => "0.204.0",
        "chi.audience" => "0.204.0",
        "chi.command(params:)" => "0.206.0",
        "chi.command(private:)" => "0.206.0",
        "ctx.reply" => "0.206.0",
        "ctx.grants" => "0.206.0",
        "ctx.panels" => "0.206.0",
        "chi.no_reload" => "0.211.0",
        "chi.on_reload" => "0.211.0",
        "ctx.reload" => "0.211.0",
        "ctx.peers.pair(folder:)" => "0.211.0",
        "ctx.peers.unpair(why:)" => "0.211.0",
        "chi.toolkit(tools:)" => "0.212.0",
        "ctx.conversation" => "0.212.0",
        "ctx.found" => "0.213.0",
        "ctx.peers.outbox" => "0.215.0",
        "ctx.peers.outbox_add" => "0.215.0",
        "ctx.peers.outbox_clear" => "0.215.0",
        "chi.service.process" => "0.220.0",
        "ctx.peers.elsewhere" => "0.220.0",
        "ctx.messages(through:)" => "0.225.0",
        "page.param" => "0.201.0",
        "page.runtime.sessions" => "0.195.0", "page.runtime.turn_excerpts" => "0.195.0",
        "page.runtime.launch_dir" => "0.195.0", "page.runtime.settings" => "0.195.0",
        "page.runtime.data_dir" => "0.199.0",
        "page.runtime.sessions(days:)" => "0.222.0", "page.runtime.sessions.days" => "0.222.0",
        "page.runtime.follow_ups" => "0.223.0",
        "page.runtime.guard_blocks" => "0.226.0",
        "ctx.redact" => "0.227.0",
        "page.runtime.turns" => "0.227.0"
        # Unreleased: "ctx.projects".
      }.freeze

      # chi.on's on_error: values. :log (the default) logs a raise and goes
      # on; :fail_closed (before_tool_call only) denies the call it raised on.
      ON_ERROR = %i[log fail_closed].freeze

      # @param bundle [String]
      # @param label [String] "<file> (bundle <name>)": what hooks and
      #   failures are named by
      # @param registries [Registries]
      # @param context [Context, nil] what handlers get as ctx
      # @param reload [Boolean] built to replace this bundle's running
      #   version (Plugin::Swap): #command and #tool let a name pass that this
      #   bundle holds now; its entries go to a swap, not #commit!
      # @param code_hash [String, nil] the load's (Source#code_hash): what a
      #   hook failure or a prompt section's later failure marks
      #   (Registries#versions; PromptSections::Section#version)
      # @param namespace [Module, nil] the load's PluginLoad<n>: which load
      #   this is (#runs?)
      def initialize(bundle:, label:, registries:, context: nil, reload: false, code_hash: nil, namespace: nil)
        @bundle = bundle
        @reload = reload
        @code_hash = code_hash
        @namespace = namespace
        @label = label
        @registries = registries
        @context = context
        @hooks = []
        @commands = []
        @annotations = []
        @tools = []
        @services = []
        @inits = []
        @toolkits = []
        @prompt_sections = []
        @peers = []
        @audiences = []
        @judgments = []
        @no_reload = nil
        @on_reload = nil
        @tool_source = nil
        @committed = false
      end

      # The Context the plugin's handlers get, for #register itself: its
      # settings, log, data_dir, and ctx.notify / ctx.card, which, shown
      # while chi starts, wait for the first turn (beside the plugins' load
      # warnings).
      # @return [Context, nil]
      def ctx = @context

      # @return [Tools::ToolIndex::Source, nil] this plugin's published tools
      def tool_source_entry = @tool_source

      def no_reload(why)
        raise ArgumentError, "no_reload needs a String" unless why.is_a?(String)
        raise ArgumentError, "no_reload needs a one-line reason of 1 to 300 characters" unless why.length.between?(1, 300) && !why.include?("\n") && !why.include?("\r")
        raise ArgumentError, "no_reload is registered twice" if @no_reload

        @no_reload = why
        nil
      end

      def on_reload(&block)
        raise ArgumentError, "on_reload needs a block" unless block
        raise ArgumentError, "on_reload is registered twice" if @on_reload

        @on_reload = block
        nil
      end

      def no_reload_why = @no_reload

      def on_reload_check
        return nil unless @on_reload

        ->(change) { @on_reload.call(change, @context) }
      end

      # A slash command the session runs: the block gets the text after the
      # name (stripped, "" for none) and the Context, and returns what to
      # show (a String) or nil for nothing. A raise is shown as an error.
      # @param name [String] "/name"; a name the session already has
      #   (built-in or another bundle's) is a load error
      # @param anytime [Boolean] runs at once on its own thread, beside a
      #   running turn, instead of being refused as busy (docs/plugins.md)
      # @param private [Boolean] answers only the screen that asked: runs at
      #   once on its own thread (as anytime), only through a held POST
      #   /command, never announced, logged or saved (docs/plugins.md)
      # @param params [Hash, nil] its fields, name => property
      #   (Commands::Params): the block gets values (a frozen Hash, String
      #   keys, checked) instead of the text
      def command(name, description, anytime: false, private: false, params: nil, &block)
        raise ArgumentError, "command #{name.inspect} needs a block" unless block

        name = name.to_s
        raise ArgumentError, "command name #{name.inspect} must look like /name (a-z, 0-9, _ and -)" unless name.match?(COMMAND_NAME)
        # A name core holds only as a fallback (Entry#fallback) is free to take.
        if (taken = @registries.commands.entries.find { |entry| entry.name == name && !entry.fallback && !own?(entry) })
          raise ArgumentError, "command #{name} is already registered (#{taken.source})"
        end
        raise ArgumentError, "command #{name} is registered twice" if @commands.any? { |cmd| cmd[:name] == name }

        fields = params.nil? ? nil : Commands::Params.build(name, params)
        # A private one runs at once on its own thread (Worker's private run).
        @commands << { name: name, description: description.to_s, anytime: anytime || private ? true : false,
                       private: private ? true : false, params: fields, block: block }
        nil
      end

      # A pill in the web's selection bar: it prepares +command+ (a command
      # line) with +template+ filled from the selected text on the lines
      # under it ({quote}: the labelled quote block Annotate makes, {text}:
      # the selection alone, {source}: answer, thinking, step, tool or
      # user), and fills the composer with it, or sends it at once with
      # +send+ (docs/plugins.md). Web only.
      # @param label [String] the pill's text, 1–40 characters
      # @param command [String] "/name" or "/name words": a command this
      #   plugin registers (checked once #register returns, so the order
      #   doesn't matter; another's is a load error)
      # @param template [String] what goes under the command line
      # @param send [Boolean] send at once instead of filling the composer
      def annotation(label, command:, template: "{quote}", send: false)
        label = label.to_s.strip
        unless label.length.between?(1, ANNOTATION_LABEL_MAX)
          raise ArgumentError, "annotation label #{label.inspect} must be 1 to #{ANNOTATION_LABEL_MAX} characters"
        end

        line = command.to_s.strip
        name = line.split(/\s/, 2).first.to_s
        raise ArgumentError, "annotation #{label}: command #{line.inspect} must start with a /name" unless name.match?(COMMAND_NAME)
        raise ArgumentError, "annotation #{label}: template must be a non-blank String" unless template.is_a?(String) && !template.strip.empty?
        raise ArgumentError, "at most #{ANNOTATIONS_MAX} annotations per plugin" if @annotations.size >= ANNOTATIONS_MAX

        @annotations << { name: name, annotation: Commands::Registry::Annotation.new(label: label, line: line, template: template,
                                                                                     sends: send ? true : false) }
        nil
      end

      # A tool the model can call: the block gets the call's arguments (a
      # frozen Hash, string keys, typed by the schema: see Tools::Args) and
      # the Context, and returns the result text ("Error: …" marks a
      # failure). A raise is the model's "Error: <message>".
      # @param name [String] a-z, 0-9 and _; a name the session already has
      #   is a load error
      # @param params [Hash] name => a JSON Schema property ({type:,
      #   description:, enum:, items:, properties:, …}) plus required: true
      # @param schema [Hash, nil] instead of params: the parameters as one
      #   JSON Schema object ({type: "object", properties:, required: […]}),
      #   an MCP server's inputSchema for example
      # @param label [String, nil] the activity line's action
      # @param preview [#call, nil] args → the activity line's params
      # @param targets [#call, nil] args → what guardrail rules match: a Hash
      #   with paths: (absolute or relative to the cwd), command: (a shell
      #   command) and cwd:, each optional
      # @param refs [#call, nil] args → the call's row's refs, display only:
      #   a list of {kind:, target:, label:, actions:} (RowRefs, Ref). Run
      #   once per call on the tool path, so it must be cheap (no I/O). One
      #   that takes two args, (args, tool_id), gets the run's id too (nil
      #   when it has none): the block reads the same one as ctx.tool_id,
      #   so an id made from it is the row's and the handler's alike
      # @param privilege [String, nil] the bundle privilege the tool
      #   declares, `"<this bundle>.<action>"` (Web::Roles::BUNDLE_NAME's
      #   shape): a participant's pair turn is refused it (the registry
      #   entry's participant: is :deny). Another bundle's prefix is a load error. Needs a chi newer than this
      #   release's.
      def tool(name, description, privilege: nil, **, &)
        spec = ToolSpec.build(name, description, privilege: privilege, **, &)
        check_privilege!(spec)
        if (taken = @registries.tools[spec.name]) && !own?(taken)
          raise ArgumentError, "tool #{spec.name} is already registered (#{taken.source})"
        end
        raise ArgumentError, "tool #{spec.name} is registered twice" if @tools.any? { |tool| tool.name == spec.name }

        @tools << spec
        nil
      end

      # The plugin's whole tool set, after #register (a plugin whose tools
      # are known only later: an MCP server that listed them). The block
      # gets a set whose #tool takes #tool's arguments; what it declares
      # replaces the plugin's tools from the next turn on: its tools not in
      # the set go, new or changed ones are registered, and the system
      # prompts are built again if anything changed. Safe from any thread:
      # the set is staged, and the turn thread applies it before the
      # turn's first model request. A name another bundle (or chi) has is
      # left out, with a notice. From a load a /reload switched away (#runs?)
      # it is dropped with a log record: its set would land over the
      # running version's tools.
      # @raise [ArgumentError] a bad tool (as #tool), or called in #register
      def replace_tools
        raise ArgumentError, "replace_tools needs a block" unless block_given?
        raise ArgumentError, "replace_tools is for after register (use chi.tool there)" unless @committed
        return retired("plugin_replace_tools_retired") unless runs?

        set = ToolSet.new
        yield set
        set.specs.each { |spec| check_privilege!(spec) }
        if (stage = @registries.stage_tools)
          stage.call(@bundle, set.specs, @context)
        elsif ToolSpec.apply(@registries.tools, @bundle, set.specs, @context)[:changed]
          tools_changed!
        end
        nil
      end

      # What #replace_tools' block declares tools on.
      class ToolSet
        # @return [Array<ToolSpec>]
        attr_reader :specs

        def initialize
          @specs = []
        end

        # As Api#tool.
        def tool(name, description, **, &)
          spec = ToolSpec.build(name, description, **, &)
          raise ArgumentError, "tool #{spec.name} is registered twice" if @specs.any? { |s| s.name == spec.name }

          @specs << spec
          nil
        end
      end

      # Run the block on a hook event (docs/hooks.md: :before_turn,
      # :after_turn, :before_tool_call, …), like a bundle's hooks/*.rb:
      # the block gets the event hash and the Context (a block may take the
      # event alone); while it runs, ctx.notify and the other helpers act
      # as this event's (Context#with_event). A block that raises is
      # logged and skipped; its first failure in this worker also tells the
      # user, once (Registries#hook_failed).
      # @param priority [Integer] lower runs first among bundle hooks
      # @param on_error [Symbol] :log, or :fail_closed for a before_tool_call
      #   guard: a raise denies that call. A plugin that registers one is a
      #   guardrail (#fail_closed?): if it then fails to load, every tool call
      #   is denied (Loader; the manifest's plugin: required: true says so
      #   before it registers anything).
      def on(event, priority: 100, on_error: :log, &block)
        raise ArgumentError, "on(#{event.inspect}) needs a block" unless block
        raise ArgumentError, "on: the event must be a Symbol or String" unless event.is_a?(Symbol) || event.is_a?(String)

        event = event.to_sym
        policy = on_error.is_a?(String) ? on_error.to_sym : on_error
        raise ArgumentError, "on(#{event.inspect}): on_error: must be :log or :fail_closed, not #{on_error.inspect}" unless ON_ERROR.include?(policy)
        if policy == :fail_closed && event != :before_tool_call
          raise ArgumentError, "on(#{event.inspect}): on_error: :fail_closed is for :before_tool_call only"
        end

        @hooks << { event: event, priority: Integer(priority), on_error: policy, block: block }
        nil
      end

      # Whether #register staged a fail-closed hook (chi.on(on_error:
      # :fail_closed)): the plugin is a guardrail, so its failing to load
      # denies every tool call (Loader).
      def fail_closed? = @hooks.any? { |hook| hook[:on_error] == :fail_closed }

      # A long-lived thing the plugin keeps (a server process): the block
      # starts it and returns what #value gives; in it, svc.on_stop { }
      # says how to stop it. It starts on first svc.value, or now with
      # eager: true (a raise then fails the plugin's load, unless the
      # plugin rescues it). The Engine stops its services when it shuts
      # down (the session's worker or a one-shot exits), newest first.
      # @param name [String, Symbol] unique in the plugin
      # @return [Service]
      def service(name, eager: false, &block)
        raise ArgumentError, "service #{name.inspect} needs a block" unless block

        name = "#{@bundle}:#{name}"
        raise ArgumentError, "service #{name} is registered twice" if @services.any? { |svc| svc.name == name }
        raise ArgumentError, "this chi has no services (plugins: false)" unless @registries.services

        service = @registries.services.add(Service.new(name, bundle: @bundle, &block))
        @services << service
        if @reload && !@committed
          @eager_services ||= []
          @eager_services << service if eager
        elsif eager
          service.start
        end
        service
      end

      # Slow setup (downloading a model, indexing a repo, logging in, an
      # MCP server's first start) that must not hold chi's start: the block
      # runs on its own thread once the session's UI can show it, not in
      # #register. It gets the Context (ctx.cancelled? says chi is shutting
      # down) and returns a short summary ("3 tools") or raises (the UIs
      # show a warn card). Every UI shows it running (the label) and done.
      # @param label [String] what it does, shown while it runs
      # @param provides_tools [Boolean] it provides what the plugin's tools
      #   need (its own, or through chi.replace_tools; the mcp bundle's
      #   index of a server's tools): a turn sent meanwhile waits for it
      #   before its first model request, up to +timeout+; a Ctrl-C ends
      #   the wait
      # @param quiet [Boolean] shown only if it fails (a background refresh)
      # @param timeout [Numeric, nil] seconds a turn waits for it (default 60)
      # @param failed [String, nil] the warn card's short title if it raises
      #   ("chrome didn't start"; default "setup failed", the label then
      #   leads the card's body)
      def init(label, provides_tools: false, quiet: false, timeout: nil, failed: nil, &block)
        raise ArgumentError, "init needs a block" unless block
        raise ArgumentError, "init needs a label" if label.to_s.strip.empty?
        raise ArgumentError, "this chi runs no init tasks (plugins: false)" unless @registries.init

        @inits << { label: label.to_s.strip, provides_tools: provides_tools ? true : false, quiet: quiet ? true : false,
                    timeout: timeout && Float(timeout), failed: failed.to_s.strip.empty? ? nil : failed.to_s.strip,
                    block: block }
        nil
      end

      def init_entries
        return [] unless @registries.plugin_tasks

        @inits.map do |init|
          @registries.plugin_tasks.build(bundle: @bundle, label: init[:label], plugin_label: @label,
                                         provides_tools: init[:provides_tools], quiet: init[:quiet],
                                         timeout: init[:timeout], failed: init[:failed], &init_task_block(init, @context))
        end
      end

      # Stop the services the plugin started: its load failed after all.
      def abort!
        @services.reverse_each(&:stop)
        nil
      end

      def start_eager!
        Array(@eager_services).each do |service|
          service.start
        rescue StandardError => e
          raise EagerServiceStartFailed.new(service, e)
        end
        nil
      end

      def services = @services.dup

      # Say the session's tools changed after #register (a plugin that
      # registers tools late): the system prompts are built again for the
      # next turn, so the model sees the new set. That costs the server its
      # cached prompt prefix once, so call it only when the set changed.
      def tools_changed!
        @registries.tools_changed&.call
        nil
      end

      # Text this session's system prompt carries (docs/plugins.md, Prompt
      # sections): the block gets the Context and returns a String (at most
      # PromptSections::MAX characters) or nil for none. It runs when the
      # prompt is built (a session's first turn, after /model or a
      # #prompt_changed!), never per request, on whatever thread builds:
      # keep it quick (no I/O beyond reading a small file) and give the same
      # text for the same inputs. A raise, a non-String or text over the
      # limit keeps the section's last good text (one warn).
      # @param name [String] a-z, 0-9, _ and -; unique in the bundle
      def prompt_section(name, &block)
        raise ArgumentError, "prompt_section #{name.inspect} needs a block" unless block

        name = name.to_s
        unless name.match?(PromptSections::NAME)
          raise ArgumentError, "prompt section name #{name.inspect} must be a-z, 0-9, _ and - (at most 32)"
        end
        raise ArgumentError, "this chi has no prompt sections (plugins: false)" unless @registries.prompt_sections
        # A reload build's own running sections are its to replace (as #own? for commands).
        if @prompt_sections.any? { |item| item[:name] == name } ||
           (!@reload && @registries.prompt_sections.registered?(@bundle, name))
          raise ArgumentError, "prompt section #{name} is registered twice"
        end

        @prompt_sections << { name: name, block: block }
        nil
      end

      # Say this session's prompt sections would now give other text (a
      # setting the plugin keeps changed): the system prompt is built again
      # at its next build (the next turn's start; a running turn keeps the
      # prompt it started with). That restarts the model server's prompt
      # cache, so a command that changes a section asks first
      # (Context#cache_confirm) and calls this only once it applies.
      def prompt_changed!
        @registries.prompt_changed&.call
        nil
      end

      # Publish tools into the session's tool index instead of declaring
      # them one by one (docs/plugins.md, "Publishing tools to the index"):
      # the model searches them with find_tools and calls one with
      # call_tool (<group>/<tool>), which chi declares once, after the
      # plugins load, when a source registered. Returns the source: its
      # #publish(groups) (ToolIndex::Group values, each with its
      # ToolIndex::Tool values) swaps in the plugin's whole list, from any
      # thread, at any time, and changes only what searches answer.
      # @param label [String] the call tool's row label (default: the bundle)
      # @param call [#call] (tool, args, ctx) → the call's result, as a
      #   tool's block returns it; +tool+ a ToolIndex::Tool the index looked
      #   up and checked, +args+ typed by its schema
      # @param acts_as [#call] (group, tool) → the name guardrail rules
      #   match for a tool from its names alone (one not published yet)
      # @param wait [#call, nil] (group) waits for a :starting group's start
      # @param prefix [String, nil] a bare name with it is taken as an
      #   acts_as as given
      # @return [Tools::ToolIndex::Source]
      def tool_source(call:, acts_as:, label: @bundle, wait: nil, prefix: nil)
        raise ArgumentError, "this chi has no tool index (plugins: false)" unless @registries.tool_index
        raise ArgumentError, "tool_source is declared twice" if @tool_source

        @tool_source = @registries.tool_index.source(bundle: @bundle, label: label, call: call, acts_as: acts_as, wait: wait,
                                                     prefix: prefix, context: @context)
      end

      TOOLKIT_NAME = /\A[a-z][a-z0-9_-]{0,31}\z/

      # A named toolkit sessions can be put on (/toolkit NAME, chi --toolkit,
      # toolkit.default, ctx.use_toolkit): +base+'s tools (a toolkit chi or
      # a bundle has) with +add+ declared and +remove+ left out, or +tools+:
      # the same form as config's toolkit.kits — a closed kit whose tools are
      # exactly the list, nothing from a base (as a base's +add:/+remove:+
      # are applied to the list), with +prompt+: text the sessions on it get
      # in their system prompt (nil: its base's, "" none; at most
      # Toolkit::PROMPT_MAX characters); +groups+: MCP source group names/globs
      # (nil inherits its base; a tools: kit defaults to []);
      # +description+: optional classifier text, not included in prompts
      # (at most Toolkit::DESCRIPTION_MAX characters). Exactly one of
      # +base+ or +tools+ (both or neither is a load error); find_tools
      # without call_tool is ignored. A name chi (full, lean, child) or
      # another bundle has is a load error, and so is a prompt that isn't
      # text or is too long; a base that doesn't resolve leaves the
      # sessions on it with every tool (Toolkit#resolve).
      def toolkit(name, base: nil, add: [], remove: [], prompt: nil, groups: nil, description: nil, tools: nil)
        name = name.to_s
        raise ArgumentError, "toolkit name #{name.inspect} must be a-z, 0-9, _ and -" unless name.match?(TOOLKIT_NAME)

        if base.respond_to?(:to_s) && !base.to_s.strip.empty? && !tools.nil?
          raise ArgumentError, "toolkit #{name}: base: and tools: together"
        end
        if base.nil? && tools.nil?
          raise ArgumentError, "toolkit #{name}: needs one of base: or tools:"
        end

        problem = Toolkit.prompt_error(prompt) || Toolkit.description_error(description) ||
                  (Toolkit.groups_error(groups) unless groups == :all) ||
                  (tools && Toolkit.tools_error(tools))
        raise ArgumentError, "toolkit #{name}: #{problem}" if problem

        if tools && tools.include?("find_tools") && !tools.include?("call_tool")
          Log.warn(:plugins, "toolkit_tools_find_tools", bundle: @bundle, code_hash: @code_hash,
                   msg: "chi.toolkit #{name} (#{@bundle}): find_tools is ignored without call_tool")
          tools = tools.reject { |tool| tool == "find_tools" }
        end

        raise ArgumentError, "this chi has no toolkits (plugins: false)" unless @registries.toolkits
        if Toolkit::BUILTIN_KITS.key?(name)
          raise ArgumentError, "toolkit #{name} is chi's own"
        elsif (taken = @registries.toolkits.find { |kit| kit.name == name && !own?(kit) })
          raise ArgumentError, "toolkit #{name} is already declared (#{taken.source})"
        end
        raise ArgumentError, "toolkit #{name} is declared twice" if @toolkits.any? { |kit| kit.name == name }

        @toolkits << Toolkit::Kit.new(name: name, base: base, tools: tools, add: add, remove: remove, prompt: prompt,
                                      groups: groups, source: @bundle, description: description, closed: !tools.nil?)
        nil
      end

      # Gone: a peer's answers come through its mailbox now (#peer). An
      # older peer bundle that still calls it fails to load with how to
      # upgrade, and chi starts without it (Plugin::Loader).
      def peer_source(*, **)
        raise ArgumentError, "chi.peer_source is gone: upgrade this bundle (chi bundle install #{@bundle} --force)"
      end

      # A peer agent this bundle speaks for (claude, codex): its messages in
      # the session's mailbox (PeerMailbox, chi peer say) become its notes
      # and may wake chi, on peer.turns. Declared here, in-process,
      # never by a file a peer can write; gone with the bundle. +name+: a
      # lowercase letter, then lowercase letters and digits; the peer's
      # label is its name capitalised.
      def peer(name)
        raise ArgumentError, "this chi has no peer registry (plugins: false)" unless @registries.peer_registry

        name = @registries.peer_registry.check!(name, bundle: @bundle)
        raise ArgumentError, "peer #{name} is declared twice" if @peers.include?(name)

        @peers << name.dup.freeze
        nil
      end

      # An audience this bundle draws (docs/plugins.md, Audiences;
      # experimental): how its copy of the session looks, never who reads it
      # or what is safe. +name+ is the audience a role reads
      # (Web::AudienceRef::BY_ROLE, core's: a name no role reads, or whose
      # role has no core input filter, is a load error); +contract+
      # Bridge::AudienceContract::VERSION; +interest+ and +outputs+ subsets
      # of the contract's lists; +projector+ ->(viewer) { obj } (#event,
      # #turn_items, optional #turn_drawing and #seed), +fold+ -> { obj },
      # +seed+ nil or ->(viewer, value) { Hash } (Bridge::Audiences::
      # Registration's). Core adds the who-fields, the input filter, the
      # text guard, the never-list and the gate (AudienceRoles); the
      # worker registers it with its Bridge at its start.
      def audience(name, contract:, interest:, outputs:, projector:, fold:, seed: nil)
        raise ArgumentError, "this chi has no audiences (plugins: false)" unless @registries.audiences
        # The worker registers audiences once, at its start.
        raise ArgumentError, "audience #{name} (bundle #{@bundle}): declare it in register, not later" if @committed

        # Here, not at load: the testing kit's file budget.
        require_relative "../bridge/audience_contract"
        require_relative "../audience_roles"
        declaration = Bridge::AudienceContract::Declaration.build(
          bundle: @bundle, name: name, role: AudienceRoles.role_for!(name, bundle: @bundle), contract: contract,
          interest: interest, outputs: outputs, projector: projector, fold: fold, seed: seed
        )
        raise ArgumentError, "audience #{declaration.name} is declared twice" if @audiences.any? { |item| item.name == declaration.name }

        @audiences << @registries.audiences.check!(declaration)
        nil
      end

      # A cheap question this bundle asks System 1 (docs/plugins.md,
      # Judgments): ctx.judge and ctx.judge_later ask it, and each ask saves a
      # run. Off until the user sets its mode in config.yml's
      # system_one.judgments, under its full name "<bundle>.<name>".
      # @param name [String] dot-separated words of a-z, 0-9, _ and -
      # @param questions [Hash, #call] id => {type:, instructions:, criteria:}
      #   ("noul", "choice" or "score"), checked now; or a callable given the
      #   ctx, returning that at each ask, where they vary per session
      # @param positive [String, Array<String>, nil] the label values that
      #   say the answer was right, for a later comparison
      # @param negative [String, Array<String>, nil] and wrong
      def judgment(name, questions:, positive: nil, negative: nil)
        raise ArgumentError, "this chi has no judgments (plugins: false)" unless @registries.judgments

        declaration = SystemOne::Judgments::Declaration.build(bundle: @bundle, name: name, questions: questions, positive: positive,
                                                              negative: negative)
        if @judgments.any? { |item| item.name == declaration.name } || @registries.judgments.declared?(declaration.name)
          raise ArgumentError, "judgment #{declaration.name} is declared twice"
        end

        @judgments << declaration
        nil
      end

      def judgment_declarations = @judgments.dup.freeze
      def audience_declarations = @audiences.dup.freeze

      # Register what was staged. Called by Loader after #register. What
      # can only be checked now (an annotation's command) is checked before
      # anything is registered: a raise here leaves the registries as they were.
      def commit!
        check!
        # What the load record keeps, read before anything is registered: a
        # raise here leaves nothing live without a record.
        @names = names
        @counts = counts
        context = @context
        each_command { |name, description, fields, handler| @registries.commands.register(name, description, **fields, &handler) }
        @tools.each { |tool| @registries.tools.register(tool.name, source: @bundle, **tool.entry_fields(context)) }
        hook_entries.each do |hook|
          @registries.hooks.register_bundle(@bundle, hook[:event], hook_name: hook[:hook_name], priority: hook[:priority], &hook[:proc])
        end
        @inits.each do |init|
          @registries.init.call(@bundle, init[:label], @label, provides_tools: init[:provides_tools], quiet: init[:quiet],
                                                               timeout: init[:timeout], failed: init[:failed], &init_task_block(init, context))
        end
        @registries.toolkits&.concat(@toolkits)
        @prompt_sections.each do |item|
          @registries.prompt_sections.add(bundle: @bundle, name: item[:name], context: context, version: @code_hash, &item[:block])
        end
        @registries.tool_index.add(@tool_source) if @tool_source
        @peers.each { |name| @registries.peer_registry.declare(name, bundle: @bundle) }
        @audiences.each { |declaration| @registries.audiences.declare(declaration) }
        @judgments.each { |declaration| @registries.judgments.declare(declaration) }
        @committed = true
      end

      # What can only be checked once #register returned (an annotation's
      # command, the peers', the audiences'); raises before anything is
      # registered. #commit! runs it, and so does a reload's Plugin::Swap
      # before its first swap.
      def check!
        check_annotations!
        @peers.each { |name| @registries.peer_registry.check!(name, bundle: @bundle) }
        @audiences.each { |declaration| @registries.audiences.check!(declaration) }
        nil
      end

      # A reload build's entries are in (Plugin::Swap): from now on it is
      # committed, as #commit! leaves it (#replace_tools works).
      def swapped_in!
        @committed = true
        nil
      end

      # What #register staged as the commands registry's entries
      # (Commands::Registry#build), for a reload's swap (Plugin::Swap); the
      # same ones #commit! registers.
      # @return [Array<Commands::Registry::Entry>]
      def command_entries
        entries = []
        each_command { |name, description, fields, handler| entries << @registries.commands.build(name, description, **fields, &handler) }
        entries
      end

      # What #register staged as the hooks registry's bundle hooks, wrapped
      # as #commit! registers them: {event:, hook_name:, priority:, proc:}.
      # @return [Array<Hash>]
      def hook_entries
        context = @context
        @hooks.map do |hook|
          block = hook[:block]
          # Never stderr (echo: false): a turn's live region is on screen. A
          # fail-closed one denies the call it raised on (Hooks.wrap's :deny).
          policy = hook[:on_error] == :fail_closed ? :deny : :log
          label = "#{"guardrail " if policy == :deny}#{@label} #{hook[:event]} hook"
          handler = Hooks.wrap(label: label, event: hook[:event], policy: policy,
                               log: [:plugins, "plugin_hook_failed"], echo: false, fields: { bundle: @bundle },
                               on_failure: hook_failed(policy)) do |event|
            # ctx's helpers act as this event's while the block runs.
            context ? context.with_event(event) { block.call(event, context) } : block.call(event, context)
          end
          { event: hook[:event], hook_name: @label.split(" ").first, priority: hook[:priority], proc: handler }
        end
      end

      # The prompt sections #register staged, each with the build's context,
      # for a reload's strict read and its swap (Plugin::Reload, Plugin::Swap).
      # @return [Array<Hash>] {name:, block:, context:, version:} (version: the
      #   load's code hash), in staged order
      def prompt_section_entries
        @prompt_sections.map { |item| { name: item[:name], block: item[:block], context: @context, version: @code_hash } }
      end

      # What #register staged as toolkit data, for Plugin::Swap and reload
      # questions.
      def toolkit_entries = @toolkits.dup

      # The tools #register staged (ToolSpec), for Plugin::ToolSpec.swap.
      # @return [Array<ToolSpec>]
      def tool_specs = @tools.dup

      # Each staged command as the registry takes it: name, description,
      # its keywords and the handler (the block with the Context).
      def each_command
        context = @context
        @commands.each do |cmd|
          block = cmd[:block]
          annotations = @annotations.select { |item| item[:name] == cmd[:name] }.map { |item| item[:annotation] }
          fields = { anytime: cmd[:anytime], source: @bundle, annotations: annotations, private_command: cmd[:private],
                     params: cmd[:params] }
          # ctx.conversation knows the call is the command's (Context#as_command).
          handler = proc { |args| context ? context.as_command { block.call(args, context) } : block.call(args, context) }
          yield cmd[:name], cmd[:description], fields, handler
        end
      end
      private :each_command

      def init_task_block(init, context) = proc { |_task = nil| init[:block].call(context) }
      private :init_task_block

      # Whether a taken name is this bundle's own, in a reload build.
      def own?(entry) = @reload && entry.source == @bundle
      private :own?

      # Whether this load is the one that runs now for its bundle
      # (Registries#running: its namespace against the running record's;
      # one test per load, not per hash). A load a reload switched away may
      # still run code: a hook fire under way at the switch, a thread of its
      # own. No such test (the test kit), or no namespace: it runs.
      def runs?
        running = @registries.running
        @namespace.nil? || running.nil? || running.call(@bundle, @namespace)
      end

      # What a hook failure does (Hooks.wrap's on_failure): its version is
      # marked failed (Registries#versions), then a load that runs tells
      # Registries#hook_failed (a fail-closed one's notice says it denies:
      # effect: :deny; the failure that marked its version names the bundle,
      # first_of:, and its hash, version:, so the line can say the ways back
      # once, of this version); a load that no
      # longer runs only writes a log record: a line of a version that is
      # gone would read as the running one's, and take its shown-once slot.
      def hook_failed(policy)
        told = @registries.hook_failed
        lambda do |label, failed|
          marked = @registries.versions&.failed(@bundle, @code_hash, hook: label, error: failed) if @code_hash
          next retired("plugin_hook_failed_retired", hook: label, failed: failed) unless runs?
          next unless told

          options = {}
          options[:effect] = :deny if policy == :deny
          options.merge!(first_of: @bundle, version: @code_hash) if marked
          told.call(label, failed, **options)
        end
      end
      private :hook_failed

      # A call from a load that no longer runs: dropped, with a log record.
      def retired(event, **fields)
        Log.warn(:plugins, event, bundle: @bundle, code_hash: @code_hash, **fields)
        nil
      end
      private :retired

      # @return [Hash] how many of each it registered (for the log), as read
      #   at #commit! once it ran
      def counts = @counts || count_all

      def count_all = { commands: @commands.size, annotations: @annotations.size, tools: @tools.size, hooks: @hooks.size,
                        services: @services.size, inits: @inits.size, toolkits: @toolkits.size,
                        prompt_sections: @prompt_sections.size,
                        tool_sources: @tool_source ? 1 : 0, peers: @peers.size, audiences: @audiences.size,
                        judgments: @judgments.size }

      # The most names #names keeps of one kind (a bound for the wire).
      NAMES_MAX = 200

      # What it registered, by name (plan C3), the same moment as #counts
      # (read at #commit! once it ran; a reload reads it before its swap):
      # a key only for a kind with entries, each a frozen list of new frozen
      # strings, valid UTF-8 (an invalid byte replaced: a label of any bytes
      # must not break the state's JSON), never the plugin's own objects,
      # nothing of the load kept, at most NAMES_MAX a kind. Named as
      # Testing::Install.registered names the kinds it has (commands as
      # "/name", inits and the tool source by their labels), hooks by event
      # (each once; how many hooks is in #counts); services ("bundle:name")
      # and judgments ("bundle.name") by their registry names. Annotations
      # are counted in #counts but have no names on purpose: each belongs
      # to a command, which is named.
      # @return [Hash{Symbol=>Array<String>}]
      def names = @names || name_all

      # The complete staged list for the in-process registry swap. #names
      # intentionally caps every kind for the state and wire output.
      def peer_names = @peers.dup

      def name_all
        {
          commands: @commands.map { |cmd| cmd[:name] }, tools: @tools.map(&:name),
          hooks: @hooks.map { |hook| hook[:event].to_s }.uniq, prompt_sections: @prompt_sections.map { |item| item[:name] },
          toolkits: @toolkits.map(&:name), peers: @peers, audiences: @audiences.map(&:name), judgments: @judgments.map(&:name),
          services: @services.map(&:name), inits: @inits.map { |init| init[:label] },
          tool_sources: @tool_source ? [@tool_source.label] : []
        }.reject { |_, list| list.empty? }.transform_values { |list| list.first(NAMES_MAX).map { |name| utf8(name) }.freeze }.freeze
      end
      private :count_all, :name_all

      # +name+ as a new frozen valid UTF-8 string (bytes read as UTF-8, any
      # other encoding converted; what is invalid or has no UTF-8 form
      # replaced with U+FFFD).
      def utf8(name)
        text = name.to_s
        text = if text.encoding == Encoding::BINARY then text.dup.force_encoding(Encoding::UTF_8)
               elsif text.encoding == Encoding::UTF_8 then text
               else text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
               end
        text.scrub.freeze
      end
      private :utf8

      # Each annotation's command is one #command staged.
      def check_annotations!
        names = @commands.map { |cmd| cmd[:name] }
        @annotations.each do |item|
          unless names.include?(item[:name])
            raise ArgumentError, "annotation #{item[:annotation].label}: #{item[:name]} is not a command this plugin registers"
          end
          # An annotation sends lines of quoted text after the name: no fields.
          if @commands.find { |cmd| cmd[:name] == item[:name] }[:params]
            raise ArgumentError, "annotation #{item[:annotation].label}: #{item[:name]} has params:, which takes no annotation"
          end
        end
      end
      private :check_annotations!

      # A tool's privilege: must name this bundle's own action
      # (`<bundle>.<action>`); ToolSpec.build checks the shape, but not the
      # prefix — it doesn't know the bundle's name. Another bundle's is a
      # load error (the check runs on every declared tool: #tool and
      # replace_tools' set alike).
      def check_privilege!(spec)
        privilege = spec.privilege
        return if privilege.nil? || privilege.start_with?("#{@bundle}.")

        raise ArgumentError, "tool #{spec.name}: privilege #{privilege.inspect} must be #{@bundle}.<action>, this bundle's own"
      end
      private :check_privilege!

      # A checked tool declaration (ToolSpec.build), for bundles: the mcp
      # bundle's token estimate calls it, installed ones included.
      # @return [ToolSpec]
      def self.tool_spec(...) = ToolSpec.build(...)
    end
  end
end
