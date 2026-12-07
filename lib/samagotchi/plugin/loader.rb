# frozen_string_literal: true

require "digest"
require_relative "api"
require_relative "context"
require_relative "../hooks"
require_relative "../log"
require_relative "../guardrails/load_failures"
require_relative "../version"
require_relative "../bundle_manifest"
require_relative "../installed_bundles"

module Samagotchi
  # Where installed bundles' plugin code is evaluated: one module per
  # bundle (Plugin::Loader.namespace_for), so two bundles defining the same
  # class name can't collide on a top-level constant.
  module Bundles; end

  module Plugin
    # What a plugin registers into: an Engine's own registries.
    # +context_for+ is (bundle_name, settings, label) → the Plugin::Context
    # its handlers get; +tools_changed+ drops what was built from the tools
    # (the Engine's system prompts); +services+ (Plugin::Services) is what
    # Engine#shutdown stops; +stage_tools+ is (bundle, specs, context),
    # chi.replace_tools' set, which the Engine applies on its turn thread;
    # +init+ adds a chi.init task (Engine#add_init_task); +toolkits+ is the
    # Engine's list of the plugins' toolkits (chi.toolkit: Toolkit::Kit);
    # +tool_index+ the Engine's Tools::ToolIndex (chi.tool_source);
    # +peer_registry+ the Engine's PeerRegistry (chi.peer);
    # +audiences+ the Engine's Bridge::AudienceContract::Declared
    # (chi.audience);
    # +prompt_sections+ the Engine's PromptSections (chi.prompt_section),
    # +prompt_changed+ rebuilds its system prompts (chi.prompt_changed!),
    # +judgments+ the Engine's SystemOne::Judgments (chi.judgment),
    # +hook_failed+ is (label, "Class: message") when a chi.on handler
    # raises, with effect: :deny for a fail-closed one
    # (HookRoutes#plugin_hook_failed).
    Registries = Struct.new(:commands, :tools, :hooks, :context_for, :tools_changed, :services, :stage_tools, :init,
                            :toolkits, :tool_index, :prompt_sections, :prompt_changed, :judgments,
                            :hook_failed, :peer_registry, :audiences, keyword_init: true)

    # Loads installed bundles' plugins (manifest plugin: {file:, sha256:})
    # into an Engine's registries (docs/plugins.md).
    #
    # For each bundle, by name: every file of the plugin (its parts, then
    # the plugin file) must match the sha256 recorded at install
    # (InstalledBundles::Dir#plugin_refusal) and chi must meet the bundle's
    # requires_chi. The parts, in their manifest order, then the file are
    # module_eval'd into one fresh module in the bundle's namespace (#namespace_for), the
    # class named like the file (plugin.rb → Plugin) is built with the
    # bundle's settings, and its #register gets a Plugin::Api. What it
    # registered takes effect only when #register returns: a plugin that
    # fails adds nothing.
    #
    # A failure is logged and added to +failures+ (not required: tool calls
    # still run), which the Engine announces once. A guardrail plugin's
    # (the manifest's plugin: required: true, read from the kept manifest:
    # InstalledBundles::Manifest#plugin_required) goes to +guardrail_failures+ as
    # required instead: every tool call is denied, as for a fail-closed
    # config hook. A bundle whose manifest.json doesn't read counts as
    # required unless its kept manifest.yml reads and names no plugin or a
    # plugin without required: true. Its chi.on(..., on_error: :fail_closed)
    # hooks deny the call they raise on (Api#on).
    module Loader
      TAG = :plugins

      module_function

      # @param registries [Registries]
      # @param failures [Guardrails::LoadFailures, nil]
      # @param guardrail_failures [Guardrails::LoadFailures, nil] where a
      #   required plugin's failure goes (the Engine's guardrail failures);
      #   nil: +failures+, still required
      # @param settings [Hash{String => Hash}] config.yml `bundles:`
      # @return [Array<String>] the bundles whose plugin loaded
      def load_installed(registries, failures: nil, guardrail_failures: nil, settings: {})
        loaded = []
        InstalledBundles.standings(holding: :plugin) do |standing|
          bundle_name = standing.name
          ok = load_bundle(bundle_name, standing.record, registries, failures: failures, guardrail_failures: guardrail_failures,
                                                                     settings: settings[bundle_name.to_s] || {}, standing: standing)
          loaded << bundle_name if ok
        end
        loaded
      rescue StandardError => e
        Log.error(TAG, "plugins_load_failed", echo: "[samagotchi:plugins] failed to load bundle plugins: #{e.class}: #{e.message}",
                                              error: e.class.name)
        loaded || []
      end

      # Whether it may load is the verdict's (InstalledBundles::Standing, then
      # Dir#plugin_refusal); what a refusal does is the loader's: a
      # failure, required for a guardrail plugin.
      # @param standing [InstalledBundles::Standing] the bundle's (built from
      #   +bundle+ when not given)
      # @return [Boolean] whether the plugin loaded
      def load_bundle(bundle_name, bundle, registries, failures: nil, guardrail_failures: nil, settings: {},
                      standing: nil)
        standing ||= InstalledBundles::Standing.of(bundle_name, bundle)
        installed = InstalledBundles::Dir.new(name: bundle_name)
        file = installed.plugin_path(bundle) unless standing.unreadable?
        basename = file ? File.basename(file) : "plugin"
        # Known before it registers anything: a guardrail that fails to load
        # (its sha, requires_chi, a raise) denies every tool call.
        required = standing.unreadable? ? unreadable_required?(bundle_name) : bundle.manifest.plugin_required
        into = required ? guardrail_failures || failures : failures
        refusal = standing.refusal || installed.plugin_refusal(bundle)
        return failed(bundle_name, basename, refusal.text, into, required: required) if refusal

        api = register_file(bundle_name, file, registries, settings: settings, parts: installed.plugin_part_paths(bundle))
        warn_unrequired(bundle_name, basename) if api.fail_closed? && !required
        Log.info(TAG, "plugin_loaded", bundle: bundle_name, file: basename, **api.counts)
        true
      rescue Exception => e # rubocop:disable Lint/RescueException -- a plugin's SyntaxError or exit must not stop chi
        raise if e.is_a?(SignalException) # Ctrl-C and kill signals are the user's

        failed(bundle_name, basename, "#{e.class}: #{e.message}", into || failures, required: required == true,
               location: file && Guardrails::LoadFailures.location(e, File.dirname(file)))
      end

      # A fail-closed hook from a plugin its manifest doesn't call required:
      # it denies the call it raises on, but a load failure would not deny.
      def warn_unrequired(bundle_name, basename)
        text = "#{label(bundle_name, basename)} has a fail-closed hook but its manifest's plugin: has no required: true, " \
               "so a failure to load it would not deny tool calls"
        Log.warn(TAG, "plugin_fail_closed_unrequired", bundle: bundle_name, file: basename, msg: text)
      end

      # Build +file+'s plugin with +settings+ and commit what its #register
      # staged into +registries+ (no sha or requires_chi check: #load_bundle
      # makes them; the test kit loads a bundle's source this way).
      # @param namespace [Module, nil] the module the file is evaluated in
      #   (default: a fresh one, #fresh_namespace)
      # @param parts [Array<String>] the plugin's parts' paths, evaluated in
      #   this order before +file+, into the same module
      # @param api_class [Class] what #register gets (Api; the test kit's
      #   recording subclass)
      # @yieldparam plugin [Object] the built plugin, before #register
      # @return [Api] the committed Api (#counts)
      # @raise [Exception] whatever the file, #register or #commit! raised,
      #   after stopping the services it started; nothing is registered
      def register_file(bundle_name, file, registries, settings: {}, namespace: nil, api_class: Api, parts: [])
        api = nil
        plugin = instantiate(bundle_name, file, settings, namespace: namespace, parts: parts)
        yield plugin if block_given?
        plugin_label = label(bundle_name, File.basename(file))
        api = api_class.new(bundle: bundle_name, label: plugin_label, registries: registries,
                            context: registries.context_for&.call(bundle_name, settings, plugin_label))
        plugin.register(api)
        api.commit!
        api
      rescue Exception # rubocop:disable Lint/RescueException -- stop its services whatever it raised
        api&.abort!
        raise
      end

      # What a plugin's hooks, notices and failures are named by.
      def label(bundle_name, basename) = "#{basename} (bundle #{bundle_name})"

      # Decide from the last readable manifest whether an unreadable record
      # might have been a required guardrail; unknown evidence fails closed.
      def unreadable_required?(bundle_name)
        path = InstalledBundles::Dir.new(name: bundle_name).kept_manifest_path
        return true unless path && File.file?(path)

        kept, problems = BundleManifest.tolerant(path: path)
        return true if problems.key?("plugin")
        return false unless kept.plugin

        kept.plugin[:required] == true
      rescue StandardError # degrade-ok: unreadable kept manifests must be treated as required
        true
      end

      # The (lazily created) namespace module for a bundle, under
      # Samagotchi::Bundles. The name is sanitized and made injective by a
      # short digest, so `my-bundle` and `my_bundle` don't collide.
      def namespace_for(bundle_name)
        raw = bundle_name.to_s
        base = raw.gsub(/[^A-Za-z0-9_]/, "_")
        base = "B_#{base}" unless base.match?(/\A[A-Z]/)
        ns_name = :"#{base}_#{Digest::MD5.hexdigest(raw)[0, 4]}"
        if Samagotchi::Bundles.const_defined?(ns_name, false)
          Samagotchi::Bundles.const_get(ns_name)
        else
          Samagotchi::Bundles.const_set(ns_name, Module.new)
        end
      end

      # module_eval each of +parts+, in order, then the file into a fresh
      # module in the bundle's namespace
      # (Samagotchi::Bundles::<bundle>::PluginLoad<n>: each load gets new
      # classes, not the last load's reopened; each eval names its own file,
      # so a backtrace or a SyntaxError names the part) and build its class
      # (plugin.rb → Plugin; my_plugin.rb → MyPlugin) as config hooks are
      # built (Hooks.build_plugin): an initialize that takes an argument
      # gets the settings.
      def instantiate(bundle_name, file, settings, namespace: nil, parts: [])
        namespace ||= fresh_namespace(bundle_name)
        parts.each { |part| namespace.module_eval(File.read(part), part, 1) }
        namespace.module_eval(File.read(file), file, 1)
        klass = Hooks.class_for(file, namespace)
        plugin = Hooks.build_plugin(klass, settings)
        raise ArgumentError, "#{klass.name.split("::").last} does not respond to #register" unless plugin.respond_to?(:register)

        plugin
      end

      LOADS = Mutex.new

      def fresh_namespace(bundle_name)
        LOADS.synchronize do
          @loads = (@loads || 0) + 1
          namespace_for(bundle_name).const_set(:"PluginLoad#{@loads}", Module.new)
        end
      end

      def failed(bundle_name, basename, reason, failures, required: false, location: nil)
        Log.warn(TAG, "plugin_not_loaded", echo: "[samagotchi:plugins] bundle '#{bundle_name}' plugin '#{basename}' not loaded: #{reason}",
                                           bundle: bundle_name, file: basename, required: required)
        failures&.add("plugin #{basename} (bundle #{bundle_name})", reason, required: required, location: location)
        false
      end
    end
  end
end
