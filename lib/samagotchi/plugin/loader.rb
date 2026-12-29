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
    # (HookRoutes#plugin_hook_failed);
    # +loaded+ is (LoadRecord) after a bundle's plugin loaded (the Engine's
    # per-bundle record);
    # +running+ is (bundle, namespace) → whether the load evaluated in
    # that namespace is the one that runs now (LoadRecord#load?; Api#runs?:
    # a load that no longer runs shows no failure line and stages no
    # tools); nil: every load runs (the test kit);
    # +pending+ is (bundle, namespace or nil): a reload's new load, set just
    # before its switch and cleared once its record is written or the
    # switch is undone, so it runs (Api#runs?) in between too;
    # +versions+ the Engine's KeptVersions (a hook failure marks its
    # load's version), nil for none.
    Registries = Struct.new(:commands, :tools, :hooks, :context_for, :tools_changed, :services, :stage_tools, :init,
                            :plugin_tasks,
                            :toolkits, :tool_index, :prompt_sections, :prompt_changed, :judgments,
                            :hook_failed, :peer_registry, :audiences, :loaded, :running, :pending, :versions,
                            keyword_init: true)

    # Where a load's bytes came from (hot reload B): +kind+ :start (the
    # load at the Engine's start), :installed or :dev (a /reload of the
    # installed copy, a --dev install's linked folder), :folder (a trial);
    # +path+ the folder for :dev and :folder, else nil.
    Origin = Data.define(:kind, :path) do
      def initialize(kind:, path: nil) = super
    end

    # What a plugin load leaves for a later reload to compare with
    # (Registries#loaded): its +code_hash+ (Source#code_hash), the
    # +namespace+ module it was evaluated in (PluginLoad<n>, removed once
    # it's switched away), its Api#counts, whether it is a +guard+
    # (required: true in its manifest, or a fail-closed hook), the
    # +source+ it evaluated (Source: the bytes as read, plain strings), its
    # +origin+ (Origin) and its Api#names (plan C3: frozen strings only;
    # nil from a caller that has none, as a spec's record).
    LoadRecord = Data.define(:bundle, :code_hash, :namespace, :counts, :guard, :source, :origin, :names,
                             :no_reload, :on_reload) do
      def initialize(bundle:, code_hash:, namespace:, counts:, guard:, source: nil, origin: nil, names: nil,
                     no_reload: nil, on_reload: nil) = super

      # Whether the load +namespace+ belongs to is this one (Api#runs?):
      # one test per load, not per hash (a hash loaded again is a new load
      # in a new namespace).
      def load?(namespace) = self.namespace.equal?(namespace)
    end

    # One file of a Source: +name+ as the record keeps it, +text+ as
    # File.read gives it (nil: the file wasn't there), +sha+ the hex of its
    # bytes (nil: missing), +raw+ the bytes as read (binary, frozen: what
    # is hashed, and what a kept version keeps: KeptVersions).
    SourceFile = Data.define(:name, :path, :text, :sha, :raw)

    # A plugin's files read once, in load order (its parts, then the plugin
    # file): what the loader checks against the record
    # (InstalledBundles::Dir#plugin_refusal's read:), hashes (#code_hash)
    # and evaluates, so a file changed on disk in between can't slip in.
    Source = Data.define(:files) do
      # @param entries [Array<Array(String, String)>] [name, path], in load order
      # @return [Source]
      def self.read(entries)
        of_texts(entries.map { |name, path| [name, path, File.file?(path) ? File.binread(path) : nil] })
      end

      # Files whose bytes the caller already has (kept under their hash, not
      # read from disk now): +path+ is what errors and backtraces name, the
      # file the user edited; it isn't read.
      # @param entries [Array<Array(String, String, String)>] [name, path, text], in load order
      # @return [Source]
      def self.of_texts(entries)
        files = entries.map do |name, path, bytes|
          raw = bytes&.b&.freeze
          SourceFile.new(name: name, path: path, text: raw && as_read(raw), sha: raw && Digest::SHA256.hexdigest(raw),
                         raw: raw)
        end
        new(files: files.freeze)
      end

      # +raw+ (binary) as File.read would give the file: tagged with the
      # default external encoding, transcoded to the default internal one
      # when that is set. The sha is the raw bytes', as the record's is.
      def self.as_read(raw)
        text = raw.dup.force_encoding(Encoding.default_external)
        text = text.encode(Encoding.default_internal) if Encoding.default_internal
        text.freeze
      end

      # A plugin given by paths alone (Loader.register_file, the test kit):
      # each named by its path under the plugin file's folder.
      def self.of_paths(file, parts = [])
        dir = "#{File.dirname(File.expand_path(file))}/"
        read((parts + [file]).map do |path|
          full = File.expand_path(path)
          [full.start_with?(dir) ? full.delete_prefix(dir) : File.basename(path), path]
        end)
      end

      # What the files name in a literal require_relative, each once, as
      # written (the plugin's own text: ReloadWords.helper_names shows
      # them). A hint only: `load`, `require File.join(__dir__, …)` or a
      # name built at run time are not seen. Such a file is not one of the
      # Source's (not hashed, not kept), and a second load in one process
      # keeps Ruby's first copy of it.
      # @return [Array<String>]
      def relative_requires
        files.flat_map do |item|
          next [] unless item.raw

          Source.relative_requires_in(item.raw).map(&:last)
        end.uniq
      end

      # [line number, name] for each literal require_relative in +text+
      # (bytes, scrubbed: a plugin's file may hold any), one line at a
      # time; a line whose first non-blank character is # is a comment and
      # skipped. chi bundle check's warning reads it too.
      # @return [Array<Array(Integer, String)>]
      def self.relative_requires_in(text)
        text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?").each_line.with_index(1).flat_map do |line, number|
          next [] if line.match?(/\A\s*#/)

          line.scan(Source::RELATIVE_REQUIRE).map { |_quote, name| [number, name] }
        end
      end

      # The hex of +name+'s bytes as read, nil when it was missing or isn't
      # one of the files.
      def digest(name) = files.find { |item| item.name == name }&.sha

      # The plugin's code hash: one sha256 over a "<name> <sha256>" line per
      # file, in load order. The same rule for a normal and a --dev install.
      # @return [String] hex
      def code_hash
        Digest::SHA256.hexdigest(files.map { |item| "#{item.name} #{item.sha}\n" }.join)
      end
    end
    # A literal `require_relative "x"` (or 'x', or in parentheses):
    # Source#relative_requires, chi bundle check's warning.
    # One \s* run before the quote, never two that overlap (a long run of
    # spaces stays linear: the backreference turns off memoization).
    Source::RELATIVE_REQUIRE = /\brequire_relative\s*(?:\(\s*)?(["'])((?:(?!\1)[^\n])*)\1/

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
      # The source labels chi's registries hold for what is not a bundle:
      # "core" (chi's own commands and tools) and "index"
      # (Tools::ToolIndex::SOURCE: the search tool and the call tool). A
      # plugin is never loaded under one of them, at a start, a reload or a
      # test load (/reload refuses one before any folder byte is read:
      # ReloadCheck). The shipped bundle "core" has no plugin.
      RESERVED_NAMES = %w[core index].freeze

      module_function

      # @param registries [Registries]
      # @param failures [Guardrails::LoadFailures, nil]
      # @param guardrail_failures [Guardrails::LoadFailures, nil] where a
      #   required plugin's failure goes (the Engine's guardrail failures);
      #   nil: +failures+, still required
      # @param settings [Hash{String => Hash}] config.yml `bundles:`
      # @param bundles [SessionBundles, nil] the ones out of the session don't
      #   load; nil: every one does
      # @return [Array<String>] the bundles whose plugin loaded
      def load_installed(registries, failures: nil, guardrail_failures: nil, settings: {}, bundles: nil)
        loaded = []
        InstalledBundles.standings(holding: :plugin) do |standing|
          bundle_name = standing.name
          next if bundles&.out?(bundle_name)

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
      # failure, required for a guardrail plugin. Every file of the plugin is
      # read once (Source): its bytes are what is checked, hashed
      # (Source#code_hash, in the plugin_loaded log record) and evaluated.
      # A load that fails leaves no namespace (#remove_namespace).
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
        return failed(bundle_name, basename, reserved_text(bundle_name), into, required: required) if reserved?(bundle_name)

        refusal = standing.refusal
        source = Source.read(installed.plugin_files(bundle)) unless refusal
        refusal ||= installed.plugin_refusal(bundle, read: source)
        return failed(bundle_name, basename, refusal.text, into, required: required) if refusal

        namespace = fresh_namespace(bundle_name)
        api = register_source(bundle_name, source, registries, settings: settings, namespace: namespace)
        committed = true # its entries are live: a raise from here on keeps its namespace
        warn_unrequired(bundle_name, basename) if api.fail_closed? && !required
        Log.info(TAG, "plugin_loaded", bundle: bundle_name, file: basename, code_hash: source.code_hash, **api.counts)
        registries.loaded&.call(LoadRecord.new(bundle: bundle_name, code_hash: source.code_hash, namespace: namespace,
                                               counts: api.counts.freeze, guard: required || api.fail_closed?,
                                               source: source, origin: Origin.new(kind: :start), names: api.names,
                                               no_reload: api.no_reload_why, on_reload: api.on_reload_check))
        true
      rescue Exception => e # rubocop:disable Lint/RescueException -- a plugin's SyntaxError or exit must not stop chi
        raise if e.is_a?(SignalException) # Ctrl-C and kill signals are the user's

        remove_namespace(namespace) unless committed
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
      #   (default: a fresh one, #fresh_namespace, removed again if the load
      #   fails; a given one is the caller's to remove)
      # @param parts [Array<String>] the plugin's parts' paths, evaluated in
      #   this order before +file+, into the same module
      # @param api_class [Class] what #register gets (Api; the test kit's
      #   recording subclass)
      # @yieldparam plugin [Object] the built plugin, before #register
      # @return [Api] the committed Api (#counts)
      # @raise [Exception] whatever the file, #register or #commit! raised,
      #   after stopping the services it started; nothing is registered
      def register_file(bundle_name, file, registries, settings: {}, namespace: nil, api_class: Api, parts: [], &)
        own = namespace.nil?
        namespace ||= fresh_namespace(bundle_name)
        register_source(bundle_name, Source.of_paths(file, parts), registries, settings: settings, namespace: namespace,
                                                                               api_class: api_class, &)
      rescue Exception # rubocop:disable Lint/RescueException -- leave no namespace of a failed load, whatever it raised
        remove_namespace(namespace) if own
        raise
      end

      # #register_file's work on files already read (Source), into
      # +namespace+.
      # @return [Api] the committed Api
      def register_source(bundle_name, source, registries, settings:, namespace:, api_class: Api, &)
        api = build(bundle_name, source, registries, settings: settings, namespace: namespace, api_class: api_class, &)
        api.commit!
        api
      rescue Exception # rubocop:disable Lint/RescueException -- stop its services whatever it raised
        api&.abort!
        raise
      end

      # Evaluate +source+ into +namespace+, build its plugin and run its
      # #register, committing nothing: the Api holds what it staged (#commit!
      # registers it; a reload's Plugin::Swap takes its entries instead).
      # @param reload [Boolean] Api's: the names this bundle holds now pass
      # @return [Api] not committed
      # @raise [Exception] whatever it raised, after stopping the services it
      #   started (Api#abort!)
      def build(bundle_name, source, registries, settings:, namespace:, api_class: Api, reload: false, reload_facts: nil)
        api = nil
        raise ArgumentError, reserved_text(bundle_name) if reserved?(bundle_name)

        plugin = instantiate_source(bundle_name, source, settings, namespace: namespace)
        yield plugin if block_given?
        plugin_label = label(bundle_name, File.basename(source.files.last.path))
        api = api_class.new(bundle: bundle_name, label: plugin_label, registries: registries, reload: reload,
                            context: registries.context_for&.call(bundle_name, settings, plugin_label, reload: reload_facts),
                            code_hash: source.code_hash, namespace: namespace)
        plugin.register(api)
        api
      rescue Exception # rubocop:disable Lint/RescueException -- stop its services whatever it raised
        api&.abort!
        raise
      end

      # Whether +bundle_name+ is one of chi's own names (RESERVED_NAMES).
      def reserved?(bundle_name) = RESERVED_NAMES.include?(bundle_name.to_s)

      def reserved_text(bundle_name) = "#{bundle_name} is one of chi's own names"

      # What a plugin's hooks, notices and failures are named by.
      def label(bundle_name, basename) = "#{basename} (bundle #{bundle_name})"

      # What a plugin's load failure is listed as (LoadFailures#add's what:,
      # #forget's).
      def failure_label(bundle_name, basename) = "plugin #{label(bundle_name, basename)}"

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
        instantiate_source(bundle_name, Source.of_paths(file, parts), settings, namespace: namespace)
      end

      # #instantiate on files already read: each file's text as read, in the
      # Source's order (the parts, then the plugin file), each eval named by
      # its path (a SyntaxError or backtrace names it). The evaluate step on
      # its own: bytes kept elsewhere come in through Source.of_texts.
      def instantiate_source(bundle_name, source, settings, namespace: nil)
        namespace ||= fresh_namespace(bundle_name)
        source.files.each do |item|
          raise Errno::ENOENT, item.path if item.text.nil?

          namespace.module_eval(item.text, item.path, 1)
        end
        file = source.files.last.path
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

      # Drop a load's namespace constant (#fresh_namespace's PluginLoad<n>),
      # so nothing names its classes: once no registry entry, object or
      # thread of that load is held either, Ruby frees them. nil, or a module
      # no longer under its name, is left as it is.
      # @param namespace [Module, nil]
      # @return [Boolean] whether a constant was removed
      def remove_namespace(namespace)
        parent_name, _, const = namespace&.name.to_s.rpartition("::")
        return false if parent_name.empty?

        parent = Object.const_get(parent_name)
        return false unless parent.const_defined?(const, false) && parent.const_get(const, false).equal?(namespace)

        parent.send(:remove_const, const)
        true
      rescue NameError
        false
      end

      def failed(bundle_name, basename, reason, failures, required: false, location: nil)
        Log.warn(TAG, "plugin_not_loaded", echo: "[samagotchi:plugins] bundle '#{bundle_name}' plugin '#{basename}' not loaded: #{reason}",
                                           bundle: bundle_name, file: basename, required: required)
        failures&.add(failure_label(bundle_name, basename), reason, required: required, location: location)
        false
      end
    end
  end
end
