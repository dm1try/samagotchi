# frozen_string_literal: true

require "time"
require_relative "../answer_display"
require_relative "../bridge/audience_contract"
require_relative "../bundle_settings_check"
require_relative "../cache_confirm"
require_relative "../client_id"
require_relative "../installed_bundles"
require_relative "../llm_context_side"
require_relative "../llm_context_batch"
require_relative "../log"
require_relative "../plugin/agent_switch"
require_relative "../plugin/context"
require_relative "../plugin/loader"
require_relative "../plugin/reload"
require_relative "../plugin/runtime"
require_relative "../plugin/start_lines"
require_relative "../plugin/reload_words"
require_relative "../project_scope"
require_relative "../projects"
require_relative "../session_chips"
require_relative "../session_inbox"
require_relative "../session_model_name"
require_relative "../session_setup"
require_relative "plugin_conversation"

module Samagotchi
  class Engine
    # The Engine as the plugins' host: loading them (Plugin::Registries), their
    # init tasks and staged tool sets (PluginTasks), Plugin::Host's view of
    # the session, ctx.messages and ctx.http's cancel. Writes only
    # @audience_declarations, @plugin_registries and @plugin_runtime (at
    # load; what runs is the runtime's: Plugin::Runtime); reads @plugin_tasks,
    # @plugin_failures, @guardrail_failures, @extension_load, @hook_routes, @tools,
    # @tool_index, @toolkit_binding, @prompt_builder, @services, @session.
    module PluginsPart
      # ctx.conversation's seat (#plugin_conversation_place).
      include PluginConversationPart

      # @return [Bridge::AudienceContract::Declared, nil] the audiences the
      #   loaded bundles draw (chi.audience; Worker#audiences); nil when no
      #   plugin loaded
      attr_reader :audience_declarations
      attr_writer :audiences_changed

      # What runs (Plugin::Runtime: the load records, a reload's pending
      # load, the kept versions, the start lines), nil when no plugin
      # loaded. A reload builds against #plugin_registries.
      # @return [Plugin::Runtime, nil]
      attr_reader :plugin_runtime

      # The Plugin::Registries the plugins loaded into (the Engine's
      # registries and the plugin host's contexts), nil when none loaded.
      attr_reader :plugin_registries

      # The Engine's hook registry and its routes to the worker and UI.
      # @return [Hooks::Registry]
      attr_reader :hooks

      # @return [HookRoutes]
      attr_reader :hook_routes

      # /reload's work (Plugin::Reload; ReloadCommand words it), on the
      # worker loop with no turn running: +bundle+'s plugin as it is on disk
      # now, or as in the bundle folder +from+ (a trial), or a version this
      # worker kept (+back+, +to+ a hash prefix), or a test bundle taken out
      # (+out+). +ask+ is (code_hash) → a CacheConfirm::Confirm to answer
      # instead of switching, asked when the new version changes a declared
      # tool or a prompt section's text (an out's: nil, when it holds a tool
      # or a section with text). A switch keeps the
      # session's trial file (Plugin::StartLines), an out drops its name;
      # Plugin::Reload takes the bundle's start line away inside the switch
      # (warnings_changed).
      # @return [Plugin::Reload::Outcome]
      def reload_plugin(bundle, ask:, from: nil, back: false, to: nil, out: false, by: :user)
        outcome = plugin_reloader.call(bundle, ask: ask, from: from, back: back, to: to, out: out, by: by)
        return outcome unless %i[reloaded out].include?(outcome.kind)

        if (dir = plugin_session_dir)
          trial = outcome.kind == :reloaded && (!from.nil? || back || !to.nil?) &&
                  Plugin::StartLines.trial?(outcome.bundle, outcome.code_hash)
          Plugin::StartLines.note(dir, outcome.bundle, outcome.code_hash, trial: trial)
        end
        outcome.kind == :reloaded && bring_in(outcome.bundle) ? outcome.with(commands_changed: true) : outcome
      end

      # A bundle that was out of the session (SessionBundles) loaded: it is
      # in from now on. Its memories show, its stand-in commands go, and the
      # name leaves the session's saved list, so a restarted worker loads it
      # too. Every way in comes here: /bundle, /reload, a question's apply
      # line, the agent's approved switch.
      # @return [Boolean] whether it was out
      def bring_in(bundle)
        return false unless @session_bundles.bring_in(bundle)

        @command_registry.drop_out(bundle)
        # A word it shared with one that is still out.
        SessionCommandCatalog.register_out_bundles(@command_registry, @session_bundles.command_words)
        if @session
          @session.bundles_out = Array(@session.bundles_out) - [bundle]
          save_quietly(@session)
          # An open tab reads its buttons, panels and chips again.
          announce_chips(@session.id)
        end
        Log.info(:plugins, "bundle_brought_in", bundle: bundle)
        true
      end
      private :bring_in

      # A context note from plugins (Plugin::ReloadWords::NOTE_SOURCE) for
      # the model's next request, through the road `chi note` takes
      # (SessionInbox.write_note; the worker loop absorbs it between turns:
      # Engine#add_context_note): ReloadCommand's after a switch, the
      # hook_failed lambda's after a switched-to version's first failure.
      # Only under a worker (a one-turn run has no loop to absorb it, and a
      # later --resume would absorb a stale one), with a session and once it
      # has a model reply (#history?: a session with no turn stays as empty
      # as it was, and the first request shows the tools as they are). On a
      # hook's thread too: file I/O only, no lock of the Engine or the
      # plugin runtime. It never raises: a note that can't be written is
      # logged (plugin_note_failed), and the switch or the hook goes on.
      # @return [String, nil] the note file's path, nil when none
      def plugin_note(text)
        id = @session&.id
        return nil unless id && interface == :worker && history?

        SessionInbox.write_note(id, text: text, source: Plugin::ReloadWords::NOTE_SOURCE, state_dir: session_state_dir)
      rescue StandardError => e
        Log.warn(:plugins, "plugin_note_failed", sid: id.to_s[0, 8], error: e.class.name, msg: e.message)
        nil
      end

      # A running section's first failure at a prompt build (PromptSections'
      # failed:, plan K1b), told as a hook's (the hook_failed lambda's): its
      # version marked failed, once; the line to the user, whose label holds
      # "(bundle NAME)" so a reload of the bundle forgets it; the note to the
      # model once the mark gives a way back. A note written here lands as a
      # hook's: a file the worker loop absorbs between turns, never in the
      # request being built.
      def prompt_section_failed(bundle, name, version, problem)
        label = "prompt section #{name} (bundle #{bundle})"
        versions = @plugin_runtime&.versions
        marked = version && versions ? versions.failed(bundle, version, hook: label, error: problem) : false
        also = Plugin::ReloadWords.ways_back(versions, bundle, code_hash: version) if marked
        line = @hook_routes.plugin_hook_failed(label, problem, effect: :section, also: also, marked: marked)
        plugin_note("#{line}. #{Plugin::ReloadWords::HOOK_NOTE}") if line && also
        nil
      end
      private :prompt_section_failed

      # The memories of +bundle+, out of the session, that its load puts into
      # the prompt: the preloads of its own and its model notes for the
      # effective model. None that the user muted.
      # @return [Hash{String => String}] name => text
      def out_memory_texts(bundle)
        its = ->(name) { @session_bundles.memory_owner(name) == bundle && !MutedMemories.muted?(name, @muted_memory_names) }
        return {} if @session_bundles.none?

        notes = model_notes(muted: @muted_memory_names, warn: false).select { |note| its.call(note.name) }
        @prompt_builder.preload_texts(&its).merge(notes.to_h { |note| [note.name, note.body] })
      end
      private :out_memory_texts

      # A Plugin::Reload over this Engine's plugins (#reload_plugin's, and
      # the agent's switch's read).
      def plugin_reloader
        Plugin::Reload.new(registries: @plugin_registries, runtime: @plugin_runtime, failures: @plugin_failures,
                           hook_routes: @hook_routes, settings: @extension_load.bundle_settings,
                           guard_failures: @guardrail_failures,
                           peer_facts: lambda { |_bundle, name|
                             id = @session&.id
                             next Plugin::Reload::PeerFacts.new unless id

                             begin
                               taken = PeerReceipts.read(id, state_dir: session_state_dir).peer(name).taken
                               waiting = PeerMailbox.messages(id, name, since: taken, state_dir: session_state_dir).size
                               Plugin::Reload::PeerFacts.new(
                                 paired: !PeerMailbox.link(id, name, state_dir: session_state_dir).nil?, waiting: waiting
                               )
                             rescue PeerMailbox::Invalid, SessionPaths::InvalidId, SystemCallError, IOError,
                                    JSON::ParserError, EncodingError => e
                               Log.warn(:plugins, "plugin_reload_peer_facts_failed", sid: id, peer: name,
                                        error: e.class.name, msg: e.message.to_s[0, 300])
                               Plugin::Reload::PeerFacts.new
                             end
                           },
                           memory_texts: ->(bundle) { out_memory_texts(bundle) },
                           kit_change: ->(bundle, kits) { @toolkit_binding.plugin_kit_change(bundle, kits) },
                           toolkit_check: ->(bundle, kits) { @toolkit_binding.validate_plugin_kits(bundle, kits) },
                           service_stop: ->(bundle, services, reason = nil) { stop_plugin_services(bundle, services, reason) },
                           audience_swap: ->(bundle) { @audiences_changed ? @audiences_changed.call(bundle) : 0 },
                           after_switch: ->(name, changed, **facts) { after_plugin_switch(name, changed, **facts) })
      end
      private :plugin_reloader

      def stop_plugin_services(bundle, services, reason = nil)
        thread = BackgroundThread.start("plugin-stop:#{bundle}", area: :plugins, kind: :one_shot,
                                        report_on_exception: false) { services.reverse_each { |service| service.stop(reason) } }
        @lifecycle_mutex.synchronize do
          @plugin_service_stop_threads.select!(&:alive?)
          @plugin_service_stop_threads << thread
        end
        thread.join(2)
        Log.warn(:plugins, "plugin_service_stop_slow", bundle: bundle, timeout_s: 2) if thread.alive?
        nil
      end
      private :stop_plugin_services

      # The agent's plugin_reload seat (Plugin::AgentSwitch, plan D;
      # ToolHost::Services#plugin_switch), nil when no plugin loaded: it
      # reads and keeps with a fresh Plugin::Reload, asks the user on the
      # approval card (GuardrailWiring#request_approval, directly) and parks
      # an approved switch in the runtime for the turn's end.
      # @return [Plugin::AgentSwitch, nil]
      def agent_switch
        return nil unless @plugin_runtime

        Plugin::AgentSwitch.new(runtime: @plugin_runtime, reader: -> { plugin_reloader },
                                approve: ->(verdict, turn) { @guardrail_wiring.request_approval(verdict, turn) },
                                words: ->(outcome, line) { ReloadCommand.new(engine: self).words(outcome, line) },
                                failures: @plugin_failures, guard_failures: @guardrail_failures,
                                session: -> { @session }, interface: -> { interface },
                                cache_reader: -> { cache_card_facts })
      end
      private :agent_switch

      # The seat for the asks of a plugin's ctx.conversation edits
      # (LLMContextBatch::Guard, messages-edit design 6;
      # #plugin_conversation_place hands it over): it asks the user
      # on the approval card (GuardrailWiring#request_approval, directly),
      # as #agent_switch does; its bracket prices the turn's model.
      # @return [LLMContextBatch::Guard]
      def edit_guard
        LLMContextBatch::Guard.new(approve: ->(verdict, turn) { @guardrail_wiring.request_approval(verdict, turn) },
                                   session: -> { @session }, interface: -> { interface },
                                   price: -> { cache_restart_price })
      end
      private :edit_guard

      # The cache-restart facts the agent's reload card may say: whether the
      # session has a model reply (a cache to restart at all), the size the
      # next turn reads again, the cached reads of the last request, and the
      # effective model's price (nil: everything left out).
      def cache_card_facts
        { history: history?, tokens: cache_restart_tokens, cached: cache_restart_cached, price: cache_restart_price }
      end
      private :cache_card_facts

      # A worker's start: the start lines of the session's trial file
      # (Plugin::Runtime#take_start_lines: a bundle that ran another version
      # until its worker left), kept for #plugin_warning until that bundle's
      # first switch, and the file removed. Nil without plugins.
      # @return [String, nil] the lines to announce ("; "), nil for none
      def plugin_start_lines!(session_dir) = @plugin_runtime&.take_start_lines(session_dir)

      # The session's folder (the trial file's), nil without a session.
      def plugin_session_dir
        id = @session&.id or return nil

        Session.session_dir(id, state_dir: session_state_dir)
      end
      private :plugin_session_dir

      # After a reload's switch (Plugin::Reload#publish calls it only for a
      # switch that stands), as #apply_staged_tools! after a set: the old
      # version's staged set dropped, the tool index's search line and the
      # published tools follow, the prompts rebuilt only when a declared tool
      # or a prompt section's text changed (one cache restart). The rebuild
      # is the last act, and runs even when one before it raised (the
      # outcome's trouble then): the prompt never keeps the old text after
      # a switch that changed it. Never with neither: a rebuild reads
      # AGENTS.md and the memory indexes again, so equal texts would still
      # change the prompt's bytes.
      def after_plugin_switch(bundle, tools_changed, prompt_changed: false, init_tasks: nil, judgments_changed: false)
        @plugin_tasks.drop_staged_tools(bundle)
        @tool_index.refresh! if tools_changed
        publish_tools!
        warn_undeclared_judgments if judgments_changed
        start_init_tasks!(init_tasks) if init_tasks
      ensure
        prompt_changed!(:reload) if tools_changed || prompt_changed
      end
      private :after_plugin_switch

      # Add a plugin's init task (Plugin::Api#init at commit); it starts with
      # #start_init_tasks!.
      def add_init_task(bundle:, label:, plugin_label:, provides_tools:, quiet:, timeout:, failed: nil, &)
        @plugin_tasks.add(bundle: bundle, label: label, plugin_label: plugin_label, provides_tools: provides_tools,
                          quiet: quiet, timeout: timeout, failed: failed, &)
      end

      # Start the init tasks not started yet, each on its own thread
      # (PluginTasks#start!).
      def start_init_tasks!(tasks = nil)
        @plugin_tasks.start!(tasks)
      end

      # The running init tasks a UI shows (not the quiet ones), for a UI that
      # joins while they run (Bridge#snapshot, with the event log held).
      # @return [Array<Hash>] {bundle:, id:, label:}
      def init_tasks
        @plugin_tasks.running
      end

      # The same setups for Running now (RunningNow::Init), those about to
      # start too, with how long each has run.
      # @return [Array<Hash>] {bundle:, id:, label:, elapsed_ms:}
      def running_init_tasks
        now = monotonic_now
        @plugin_tasks.tasks.select { |task| %i[starting running].include?(task.state) && !task.quiet }
                     .map { |task| { bundle: task.bundle, id: task.id, label: task.label, elapsed_ms: ((now - task.started_at) * 1000).round } }
      end

      # The services with a process that runs (Plugin::Service#process=), for
      # Running now (RunningNow::Services). Never waits for a start.
      # @return [Array<Hash>] {id:, bundle:, label:, pid:, elapsed_ms:}
      def running_services
        @services.to_a.filter_map do |service|
          process = service.running_process or next
          { id: service.name, bundle: service.bundle, label: service.name.delete_prefix("#{service.bundle}:"), **process }
        end
      end

      # Wait for the running init tasks that provide tools (PluginTasks#await).
      # @return [Boolean] whether it waited
      def await_init_tasks(controller = nil, on_event = nil)
        @plugin_tasks.await(controller, on_event)
      end

      # The init task this thread runs, or nil.
      def current_init_task = @plugin_tasks.current
      private :current_init_task

      private

      def load_plugins
        host = plugin_host
        runtime = @plugin_runtime = Plugin::Runtime.new(failures: @plugin_failures, guard_failures: @guardrail_failures,
                                                        bundles: @session_bundles)
        @plugin_registries = Plugin::Registries.new(
          commands: @command_registry, tools: @tools, hooks: @hooks,
          context_for: lambda { |bundle, settings, label, reload: nil|
            Plugin::Context.new(bundle: bundle, label: label, settings: settings, host: host, reload: reload, **plugin_edges)
          },
          tools_changed: -> { tools_changed! },
          services: @services,
          plugin_tasks: @plugin_tasks,
          stage_tools: ->(bundle, specs, context) { stage_tools(bundle, specs, context) },
          init: lambda { |bundle, label, plugin_label, provides_tools:, quiet:, timeout:, failed: nil, &block|
            add_init_task(bundle: bundle, label: label, plugin_label: plugin_label, provides_tools: provides_tools,
                          quiet: quiet, timeout: timeout, failed: failed, &block)
          },
          toolkits: @toolkit_binding.plugin_kits,
          tool_index: @tool_index,
          peer_registry: @peer_registry,
          audiences: (@audience_declarations = Bridge::AudienceContract::Declared.new),
          prompt_sections: @prompt_sections,
          prompt_changed: -> { prompt_changed! },
          judgments: @judgments,
          # The failure that marked its version failed (first_of: its
          # bundle, version: its hash) also says the ways back, when there are any: only a
          # version this worker switched to has one, and only its line goes
          # to the model too (#plugin_note), never a start version's.
          hook_failed: lambda { |hook, failed, effect: :log, first_of: nil, version: nil|
            also = Plugin::ReloadWords.ways_back(runtime.versions, first_of, code_hash: version) if first_of
            line = @hook_routes.plugin_hook_failed(hook, failed, effect: effect, also: also, marked: !first_of.nil?)
            plugin_note("#{line}. #{Plugin::ReloadWords::HOOK_NOTE}") if line && also
          },
          # Four members, never one runtime: a reload's copy of this struct
          # drops only loaded (Plugin::Reload#build), and its Api keeps
          # running and versions for good.
          loaded: runtime.method(:loaded),
          running: runtime.method(:runs?),
          pending: runtime.method(:pending),
          versions: runtime.versions
        )
        # What plugins show while they load (an MCP server that didn't
        # start) waits for the first turn, beside the load warnings: no UI
        # is there yet, and the Engine isn't built.
        @extension_load.load_plugins(@plugin_registries, failures: @plugin_failures, bundles: @session_bundles) do
          warn_undeclared_judgments
          warn_bundle_settings
        end
      end

      # More keywords for each Plugin::Context (http_transport:, sessions:): none here, the
      # test kit's Engine (Testing::LiveSession) gives its doubles.
      def plugin_edges = {}
      private :plugin_edges

      # config.yml bundles: names and keys that do nothing (BundleSettingsCheck)
      # and bundle.on_demand's names that can't be out (SessionBundles),
      # held like the judgments' line, for the same reason. Logged by every
      # Engine; shown by the first to find them (BundleSettingsCheck.unshown).
      def warn_bundle_settings
        lines = BundleSettingsCheck.warnings(@extension_load.bundle_settings) + SessionBundles.config_warnings
        lines.each { |line| Log.warn(:config, "bundle_setting_unknown", msg: line) }
        BundleSettingsCheck.unshown(lines).each { |line| hook_notify(line, :warn, "config") }
      end
      private :warn_bundle_settings

      # Held with the plugins' own notices, so every UI gets it: a worker's
      # stderr goes nowhere.
      def warn_undeclared_judgments
        @warned_undeclared_judgments ||= Set.new
        @judgments.undeclared.each do |name|
          # Declared once its bundle loads (a judgment's first word is it).
          next if @session_bundles.out?(name.split(".").first)
          next unless @warned_undeclared_judgments.add?(name)

          Log.warn(:config, "judgment_undeclared", judgment: name)
          hook_notify("system_one.judgments.#{name}: no loaded bundle declares it, so it does nothing", :warn, "config")
        end
      end
      private :warn_undeclared_judgments

      # Keep a plugin's new tool set (chi.replace_tools, from any thread)
      # for the turn thread (PluginTasks#stage_tools).
      def stage_tools(bundle, specs, context)
        @plugin_tasks.stage_tools(bundle, specs, context)
      end
      private :stage_tools

      # Apply the staged tool sets, on the turn thread, before the turn's
      # system prompt is built (PluginTasks#apply_staged_tools!). A changed
      # set may change the chi group the search tool's description counts
      # (a plugin tool the toolkit leaves out). Publishes the Registry it
      # leaves (#publish_tools!).
      # @return [Boolean] whether the tools changed
      def apply_staged_tools!
        changed = @plugin_tasks.apply_staged_tools!
        @tool_index.refresh! if changed
        publish_tools!
        changed
      end
      public :apply_staged_tools!

      # The tools changed (a plugin's chi.tools_changed!): the system prompts,
      # which declare them, are built again on the next turn.
      def tools_changed!
        prompt_changed!
      end

      # A plugin's prompt section would give other text now
      # (chi.prompt_changed!): the system prompts are built again at their
      # next build (the next turn's start; a running turn keeps the prompt it
      # started with). One cache restart: the plugin's command asked first
      # (Plugin::Context#cache_confirm). +why+: the log's word for it.
      def prompt_changed!(why = :plugin)
        reset_prompt!(why)
      end
      public :prompt_changed!

      # What a Plugin::Context reads and calls: the session now, and the
      # hook runtime's notify and ask_user.
      def plugin_host
        Plugin::Host.new(
          session_id: -> { @session&.id },
          cwd: -> { @session&.working_directory },
          messages: -> { plugin_messages },
          messages_partial: -> { turn_running? && @running_turn_messages.nil? },
          turn_running: -> { turn_running? },
          notify: ->(text, level, label, fallback_for: nil) { hook_notify(text, level, label, fallback_for: fallback_for) },
          ask_user: ->(question) { hook_ask_user(question) },
          # An init task's is its own (a Ctrl-C ends a turn, not the task).
          cancelled: lambda {
            (task = current_init_task) ? task.cancelled? : active_cancel_controller&.cancelled?
          },
          current_cancel: -> { (task = current_init_task) ? task.cancel : active_cancel_controller },
          card: ->(**card) { show_card(**card) },
          steer: ->(text, label) { steer(text, source: hook_source(label)) },
          stop_turn: ->(reason, label) { hook_stop_turn(reason, label) },
          stop_generation: ->(reason, label) { hook_stop_generation(reason, label) },
          toolkit: -> { @toolkit_binding.name },
          declared_tools: -> { toolkit_explained.declared.map(&:name) },
          use_toolkit: ->(name) { use_toolkit(name) },
          load_tools: ->(names, bundle) { load_tools(names, bundle) },
          cancel_controller: ->(handler: false) { plugin_cancel_controller(handler: handler) },
          ask_model: lambda { |request, timeout:, max_tokens:, cancel_controller:, model: nil, source: nil|
            ask_side_model(request, timeout: timeout, max_tokens: max_tokens, cancel_controller: cancel_controller,
                                    model: model, source: source)
          },
          model_name: -> { effective_model_ref },
          fork_model: lambda {
            @session && @session.model_name == effective_model_ref ? SessionModelName.carry(@session) : effective_model_ref
          },
          model_key: -> { @model_binding.model_key },
          # The names a models: map looks the model up under; [] when it doesn't resolve.
          model_names: lambda do
            effective_model.names
          rescue StandardError
            []
          end,
          state_dir: -> { session_state_dir },
          projects: lambda {
            session = @session
            next [] unless session&.id

            own_project = session.project_root || ProjectScope.root_for(session.working_directory)
            Projects.rows(state_dir: session_state_dir, own_project: own_project, muted: @hidden_memories)
          },
          secrets_store: ->(bundle) { Plugin::Secrets::FileStore.for_bundle(bundle) },
          chips: -> { plugin_chips_store },
          commands: -> { @command_registry },
          grants: -> { session_grants },
          panels: -> { plugin_panels_store },
          panel_names: ->(bundle) { installed_panel_names(bundle) },
          sign_in: ->(bundle, **options, &build) { start_sign_in(bundle: bundle, build: build, **options) },
          scratch: -> { @scratch },
          setup: -> { SessionSetup.of(@session, forked: true) },
          # The files whose text the built system prompt holds; [] until a
          # build and after a rebuild that drops them (SystemPrompt#prompt_files
          # returns [] itself: the || keeps a nil builder safe).
          prompt_files: -> { @prompt_builder&.prompt_files || [] },
          frontend: -> { interface },
          cost: -> { @metrics.cost },
          usage: -> { @metrics.usage },
          turn_author: -> { turn_author },
          turn_interactive: -> { ClientId.interactive?(turn_context&.origin&.client_id) },
          # A plugin's prompt section is in the stable part: a full re-read.
          cache_confirm: ->(line, changed) { CacheConfirm.ask(line: line, cost: :full, changed: changed, engine: self) },
          candidate_proposed: ->(_candidate) { judge_late_candidates },
          judgments: -> { @judgments },
          conversation: ->(handler) { plugin_conversation_place(handler) }
        )
      end

      # The session's chip store ctx.chips writes through (SessionChips),
      # nil with no session; a change announces :chips_updated.
      def plugin_chips_store
        id = @session&.id or return nil

        SessionChips.new(id, state_dir: session_state_dir, on_change: -> { announce_chips(id) })
      end
      private :plugin_chips_store

      # The session's store of panel words ctx.panels writes through
      # (SessionChips over Plugin::PanelWords::FILE), nil with no session; a
      # change announces :chips_updated, as a chip's.
      def plugin_panels_store
        id = @session&.id or return nil

        SessionChips.new(id, state_dir: session_state_dir, file: Plugin::PanelWords::FILE, on_change: -> { announce_chips(id) })
      end
      private :plugin_panels_store

      # +bundle+'s session_bar panels' names from its installed manifest
      # (InstalledBundles, cached by stat), nil when it isn't installed or
      # usable here (a dev source: ctx.panels checks a name's shape alone).
      def installed_panel_names(bundle)
        standing = InstalledBundles.standing(bundle.to_s)
        return nil unless standing&.usable?

        standing.record.manifest.panels.select { |panel| panel.slot == "session_bar" }.map(&:name)
      rescue StandardError
        nil
      end
      private :installed_panel_names

      # :chips_updated (no chips in it: an open tab reads GET …/context
      # again), after a bundle's chip change was written. Under the event
      # lock; the write itself is outside it.
      def announce_chips(session_id)
        synchronize_events { announce(type: :chips_updated, session_id: session_id, at: Time.now.utc.iso8601(3)) }
      rescue StandardError => e
        Log.warn(:plugins, "chips_announce_failed", error: e.class.name, msg: e.message)
      end

      # The controller a plugin's ctx.http call without cancel: stops with
      # (docs/plugins.md): an init task's own, else the running turn's for the
      # turn's own work until the turn has ended (TurnState#own_controller); nil
      # for an anytime command, a service or a thread of the plugin's.
      def plugin_cancel_controller(handler:)
        (task = current_init_task) ? task.cancel : @turn_state.own_controller(handler: handler)
      end
      private :plugin_cancel_controller

      # A plugin's ctx.messages: the conversation without the system prompt
      # (a session saved by an older chi's REPL may start with it), and,
      # while a turn runs, the turn so far from the Bridge (plan O1). Read
      # with the event log held, so a turn is in exactly one of the two.
      # Hidden or masked entries come as the model reads them
      # (LLMContextView.side; a running turn's edits show after it ends).
      def plugin_messages
        synchronize_events do
          messages = AnswerDisplay.strip_all(LLMContextView.side(messages_checkpoint))
          first = messages.first
          messages = messages.drop(1) if first && first[:role].to_s == "system" && first[:kind].to_s.empty?
          running = turn_running? && @running_turn_messages ? Array(@running_turn_messages.call) : []
          messages + running
        end
      end
      private :plugin_messages
    end
  end
end
