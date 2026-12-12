# frozen_string_literal: true

require_relative "kept_versions"
require_relative "loader"
require_relative "start_lines"
require_relative "../installed_bundles"
require_relative "../log"

module Samagotchi
  module Plugin
    # What runs in one Engine's plugins (plan C0): the load record per
    # bundle (Registries#loaded), a reload's pending load between its switch
    # and its record (Registries#pending), the versions this Engine read
    # (KeptVersions) and the start lines of a worker's start
    # (StartLines#take_left). One per Engine (Engine#plugin_runtime), made
    # where the plugins load; it holds no Proc into the Engine.
    #
    # It does not own the switch (Plugin::Reload, Plugin::Swap), the
    # registries or the failure lines' texts (Guardrails::LoadFailures,
    # HookRoutes).
    #
    # Threads: a switch (Plugin::Reload) runs its registry change and its
    # bookkeeping inside #switching. Nothing else takes its mutex: #record,
    # #loaded, #pending, #runs?, #versions and the start lines are
    # lock-free (hooks' threads call #runs? during a switch; the
    # Bridge reads #start_text with the event log held). Their hashes are
    # replaced, never changed in place, by the one writer (the worker loop).
    # Lock order: this mutex, then KeptVersions' lock, then LoadFailures'.
    # Nothing under it announces an event or takes the Engine's event lock.
    class Runtime
      # @return [KeptVersions] the versions this Engine read
      attr_reader :versions

      # @param failures [Guardrails::LoadFailures] the plugin failures
      # @param guard_failures [Guardrails::LoadFailures, nil] where a required
      #   plugin's start failure went
      def initialize(failures:, guard_failures: nil)
        @failures = failures
        @guard_failures = guard_failures
        @versions = KeptVersions.new
        @records = {}.freeze
        @pending = {}.freeze
        @start_lines = {}.freeze
        @mutex = Mutex.new
      end

      # What +bundle+'s plugin load left (LoadRecord), nil when it didn't load.
      # @return [LoadRecord, nil]
      def record(bundle) = @records[bundle.to_s]

      # A load ran (Registries#loaded: a start load, a reload's switch): its
      # record is kept and its version becomes the running one
      # (KeptVersions#ran). A raise in the keeping is logged: it runs after
      # a reload's point of no return, so it can't skip the old namespace's
      # removal or the forgotten failure lines.
      def loaded(record)
        @records = @records.merge(record.bundle.to_s => record).freeze
        @versions.ran(record)
      rescue StandardError => e
        Log.warn(:plugins, "plugin_version_keep_failed", bundle: record.bundle, error: e.class.name, msg: e.message.to_s[0, 300])
      end

      # A reload's new load runs from just before its switch until its
      # record is written (Registries#pending): +namespace+, or nil to clear.
      def pending(bundle, namespace)
        bundle = bundle.to_s
        @pending = (namespace ? @pending.merge(bundle => namespace) : @pending.except(bundle)).freeze
        nil
      end

      # The pending load's namespace of +bundle+, nil for none.
      def pending_load(bundle) = @pending[bundle.to_s]

      # Whether the load in +namespace+ is the one that runs now for
      # +bundle+ (Api#runs?): no record runs (a plugin the test kit loaded),
      # the record's load does, and so does the pending one.
      def runs?(bundle, namespace)
        record = record(bundle)
        record.nil? || record.load?(namespace) || pending_load(bundle).equal?(namespace)
      end

      # A worker's start: the start lines of the session's trial file (a
      # bundle that ran another version until its worker left), kept until
      # that bundle's first switch, and the file removed.
      # @return [String, nil] the lines to announce ("; "), nil for none
      def take_start_lines(session_dir)
        left = StartLines.take_left(session_dir, running: ->(name) { record(name)&.code_hash },
                                                 installed: ->(name) { InstalledBundles.standing(name)&.record&.plugin })
        @start_lines = @start_lines.merge(left).freeze
        left.each { |name, item| Log.info(:plugins, "plugin_start_line", bundle: name, line: item.line) }
        left.empty? ? nil : left.values.map(&:line).join("; ")
      end

      # A switch of +bundle+ takes its start line away.
      # @return [String, nil] the line it dropped
      def drop_start_line(bundle)
        item = @start_lines[bundle.to_s] or return nil

        @start_lines = @start_lines.except(bundle.to_s).freeze
        item.line
      end

      # The start lines that stand ("; "), nil for none
      # (Engine#plugin_warning, on Bridge threads too: no lock).
      # @return [String, nil]
      def start_text
        lines = @start_lines.values.map(&:line)
        lines.empty? ? nil : lines.join("; ")
      end

      # A switch's registry change and its bookkeeping (Plugin::Reload).
      # Not reentrant.
      def switching(&) = @mutex.synchronize(&)
    end
  end
end
