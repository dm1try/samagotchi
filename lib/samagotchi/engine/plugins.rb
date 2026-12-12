# frozen_string_literal: true

require "time"
require_relative "../answer_display"
require_relative "../bridge/audience_contract"
require_relative "../bundle_settings_check"
require_relative "../cache_confirm"
require_relative "../client_id"
require_relative "../installed_bundles"
require_relative "../log"
require_relative "../plugin/context"
require_relative "../plugin/kept_versions"
require_relative "../plugin/loader"
require_relative "../plugin/reload"
require_relative "../plugin/start_lines"
require_relative "../plugin/reload_words"
require_relative "../session_chips"
require_relative "../session_setup"

module Samagotchi
  class Engine
    # The Engine as the plugins' host: loading them (Plugin::Registries), their
    # init tasks and staged tool sets (PluginTasks), Plugin::Host's view of
    # the session, ctx.messages and ctx.http's cancel. Writes only
    # @audience_declarations, @plugin_registries, @plugin_loads, @plugin_versions, @plugin_pending and
    # @plugin_start_lines (at load, a worker's start and a reload); reads @plugin_tasks, @extension_load, @hook_routes, @tools,
    # @tool_index, @toolkit_binding, @prompt_builder, @session.
    module PluginsPart
      # @return [Bridge::AudienceContract::Declared, nil] the audiences the
      #   loaded bundles draw (chi.audience; Worker#audiences); nil when no
      #   plugin loaded
      attr_reader :audience_declarations

      # What +bundle+'s plugin load left (Plugin::LoadRecord: its code hash,
      # namespace, counts, guard mark), nil when it didn't load. Kept for a
      # reload (hot reload A2), which builds against #plugin_registries.
      # @return [Plugin::LoadRecord, nil]
      def plugin_load(bundle) = (@plugin_loads || {})[bundle.to_s]

      # The Plugin::Registries the plugins loaded into (the Engine's
      # registries and the plugin host's contexts), nil when none loaded.
      attr_reader :plugin_registries

      # The versions of each plugin this Engine read (Plugin::KeptVersions,
      # hot reload B: the start one, each reload's), nil when none loaded.
      # @return [Plugin::KeptVersions, nil]
      attr_reader :plugin_versions

      # Whether +load+'s plugin load (its namespace) is the one that runs
      # now for its bundle: the one test for a load that no longer runs
      # (Plugin::Api#runs?). No record (a plugin the test kit loaded) runs;
      # so does a reload's new load between its switch and its record (the
      # pending one, Registries#pending).
      def plugin_load_runs?(bundle, namespace)
        record = plugin_load(bundle)
        record.nil? || record.load?(namespace) || (@plugin_pending || {})[bundle.to_s].equal?(namespace)
      end
      private :plugin_load_runs?

      # /reload's work (Plugin::Reload; ReloadCommand words it), on the
      # worker loop with no turn running: +bundle+'s plugin as it is on disk
      # now, or as in the bundle folder +from+ (a trial), or a version this
      # worker kept (+back+, +to+ a hash prefix). +ask+ is (code_hash) → a
      # CacheConfirm::Confirm to answer instead of switching, asked when the
      # new version changes a declared tool. A switch keeps the session's
      # trial file (Plugin::StartLines) and takes the bundle's start line
      # away (its standing lines changed: warnings_changed).
      # @return [Plugin::Reload::Outcome]
      def reload_plugin(bundle, ask:, from: nil, back: false, to: nil)
        outcome = Plugin::Reload.new(registries: @plugin_registries, record: ->(name) { plugin_load(name) },
                                     failures: @plugin_failures, hook_routes: @hook_routes,
                                     settings: @extension_load.bundle_settings, guard_failures: @guardrail_failures,
                                     versions: @plugin_versions,
                                     after_switch: ->(name, changed) { after_plugin_switch(name, changed) })
                                .call(bundle, ask: ask, from: from, back: back, to: to)
        return outcome unless outcome.kind == :reloaded

        if (dir = plugin_session_dir)
          trial = (!from.nil? || back || !to.nil?) &&
                  Plugin::StartLines.trial?(outcome.bundle, outcome.code_hash,
                                            start: @plugin_versions&.start_version(outcome.bundle)&.code_hash)
          Plugin::StartLines.note(dir, outcome.bundle, outcome.code_hash, trial: trial)
        end
        dropped = (@plugin_start_lines || {}).delete(outcome.bundle)
        dropped ? outcome.with(warnings_changed: true) : outcome
      end

      # A worker's start: the start lines of the session's trial file
      # (Plugin::StartLines#take: a bundle that ran a tried version until
      # its worker left), kept for #plugin_warning until that bundle's first
      # switch, and the file removed.
      # @return [String, nil] the lines to announce ("; "), nil for none
      def plugin_start_lines!(session_dir)
        lines = Plugin::StartLines.take(session_dir, running: ->(name) { plugin_load(name)&.code_hash },
                                                     installed: ->(name) { InstalledBundles.standing(name)&.record&.plugin })
        (@plugin_start_lines ||= {}).merge!(lines)
        lines.each { |name, line| Log.info(:plugins, "plugin_start_line", bundle: name, line: line) }
        lines.empty? ? nil : lines.values.join("; ")
      end

      # The start lines that stand ("; "), nil for none: part of
      # #plugin_warning.
      # @return [String, nil]
      def plugin_start_text
        lines = (@plugin_start_lines || {}).values
        lines.empty? ? nil : lines.join("; ")
      end

      # The session's folder (the trial file's), nil without a session.
      def plugin_session_dir
        id = @session&.id or return nil

        Session.session_dir(id, state_dir: session_state_dir)
      end
      private :plugin_session_dir

      # After a reload's switch, as #apply_staged_tools! after a set: the old
      # version's staged set dropped, the tool index's search line and the
      # published tools follow, the prompts rebuilt only when a declared tool
      # changed (one cache restart).
      def after_plugin_switch(bundle, tools_changed)
        @plugin_tasks.drop_staged_tools(bundle)
        @tool_index.refresh! if tools_changed
        publish_tools!
        prompt_changed! if tools_changed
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
      def start_init_tasks!
        @plugin_tasks.start!
      end

      # The running init tasks a UI shows (not the quiet ones), for a UI that
      # joins while they run (Bridge#snapshot, with the event log held).
      # @return [Array<Hash>] {bundle:, id:, label:}
      def init_tasks
        @plugin_tasks.running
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
        @plugin_loads = {}
        @plugin_versions = Plugin::KeptVersions.new
        @plugin_pending = {}
        @plugin_registries = Plugin::Registries.new(
          commands: @command_registry, tools: @tools, hooks: @hooks,
          context_for: lambda { |bundle, settings, label|
            Plugin::Context.new(bundle: bundle, label: label, settings: settings, host: host)
          },
          tools_changed: -> { tools_changed! },
          services: @services,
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
          # bundle) also says the ways back, when there are any.
          hook_failed: lambda { |hook, failed, effect: :log, first_of: nil|
            also = Plugin::ReloadWords.ways_back(@plugin_versions, first_of) if first_of
            @hook_routes.plugin_hook_failed(hook, failed, effect: effect, also: also)
          },
          loaded: lambda { |record|
            @plugin_loads[record.bundle] = record
            keep_plugin_version(record)
          },
          running: ->(bundle, namespace) { plugin_load_runs?(bundle, namespace) },
          pending: ->(bundle, namespace) { namespace ? @plugin_pending[bundle] = namespace : @plugin_pending.delete(bundle) },
          versions: @plugin_versions
        )
        # What plugins show while they load (an MCP server that didn't
        # start) waits for the first turn, beside the load warnings: no UI
        # is there yet, and the Engine isn't built.
        @extension_load.load_plugins(@plugin_registries, failures: @plugin_failures) do
          warn_undeclared_judgments
          warn_bundle_settings
        end
      end

      # Keep a load's version (KeptVersions#ran). It runs after a reload's
      # point of no return: a raise here is logged, so it can't skip the old
      # namespace's removal or the forgotten failure lines.
      def keep_plugin_version(record)
        @plugin_versions.ran(record)
      rescue StandardError => e
        Log.warn(:plugins, "plugin_version_keep_failed", bundle: record.bundle, error: e.class.name, msg: e.message.to_s[0, 300])
      end
      private :keep_plugin_version

      # config.yml bundles: names and keys that do nothing (BundleSettingsCheck),
      # held like the judgments' line, for the same reason. Logged by every
      # Engine; shown by the first to find them (BundleSettingsCheck.unshown).
      def warn_bundle_settings
        lines = BundleSettingsCheck.warnings(@extension_load.bundle_settings)
        lines.each { |line| Log.warn(:config, "bundle_setting_unknown", msg: line) }
        BundleSettingsCheck.unshown(lines).each { |line| hook_notify(line, :warn, "config") }
      end
      private :warn_bundle_settings

      # Held with the plugins' own notices, so every UI gets it: a worker's
      # stderr goes nowhere.
      def warn_undeclared_judgments
        @judgments.undeclared.each do |name|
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
      # (Plugin::Context#cache_confirm).
      def prompt_changed!
        @prompt_builder&.reset!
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
          model_key: -> { @model_binding.model_key },
          # The names a models: map looks the model up under; [] when it doesn't resolve.
          model_names: lambda do
            effective_model.names
          rescue StandardError
            []
          end,
          state_dir: -> { session_state_dir },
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
          judgments: -> { @judgments }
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
      def plugin_messages
        synchronize_events do
          messages = AnswerDisplay.strip_all(messages_checkpoint)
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
