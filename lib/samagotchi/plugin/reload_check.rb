# frozen_string_literal: true

require_relative "loader"

module Samagotchi
  module Plugin
    # Step 1 of a reload asked as a question (Plugin::Reload's refusal, and
    # Runtime#state's reload key): may a reload of this bundle start, by
    # what runs and what is installed? One rule, two askers. "Yes" means
    # only that step 1 lets it start: a file with an error is still refused
    # at step 2.
    module ReloadCheck
      # Api#counts keys a reloadable plugin has none of (the first scope:
      # hooks, commands, tools and annotations only).
      OUT_OF_SCOPE = %i[services inits toolkits prompt_sections tool_sources peers audiences judgments].freeze

      # The answer: +kind+ :ok, or the Reload::Outcome kind step 1 refuses
      # with (:reserved, :unknown, :removed, :refused, :no_plugin, :guard,
      # :not_at_start, :out_of_scope), +detail+ as that Outcome's (the
      # verdict's text, :failed_at_start, the counts' keys); +start_failures+
      # the failure lines the bundle's plugin left at the start (:ok only).
      Verdict = Data.define(:kind, :detail, :start_failures) do
        def initialize(kind:, detail: nil, start_failures: [])
          super
        end

        def ok? = kind == :ok
      end

      module_function

      # @param running [LoadRecord, nil] the bundle's running load
      # @param standing [InstalledBundles::Standing, nil] nil: not installed
      # @param failures [Guardrails::LoadFailures] the plugin failures
      # @param guard_failures [Guardrails::LoadFailures, nil] where a required
      #   plugin's start failure went
      # @return [Verdict]
      def call(bundle, running:, standing:, failures:, guard_failures: nil)
        # chi's own names (Loader::RESERVED_NAMES): never a plugin's.
        return Verdict.new(kind: :reserved) if Loader.reserved?(bundle)
        return Verdict.new(kind: running ? :removed : :unknown) unless standing

        start_failures = failure_lines(failures, bundle)
        return Verdict.new(kind: :refused, detail: standing.refusal.text) if standing.unreadable?
        return Verdict.new(kind: :no_plugin) unless standing.record.plugin
        # A required plugin's start failure is a guardrail line, not a plugin one.
        if running.nil? && guard_failures && !failure_lines(guard_failures, bundle).empty?
          return Verdict.new(kind: :guard, detail: :failed_at_start)
        end
        return Verdict.new(kind: :not_at_start) if running.nil? && start_failures.empty?

        keys = running ? out_of_scope(running.counts) : []
        return Verdict.new(kind: :out_of_scope, detail: keys) unless keys.empty?
        return Verdict.new(kind: :guard) if running&.guard || standing.record.manifest.plugin_required

        Verdict.new(kind: :ok, start_failures: start_failures)
      end

      # The failure lines +bundle+'s plugin left in +failures+ (a
      # Guardrails::LoadFailures; nil reads as none): the loader's label,
      # "plugin FILE (bundle NAME)" (Loader.failure_label).
      # @return [Array<Guardrails::LoadFailures::Failure>]
      def failure_lines(failures, bundle)
        return [] unless failures

        failures.list.select { |failure| failure.what.start_with?("plugin ") && failure.what.end_with?("(bundle #{bundle})") }
      end

      # @return [Array<Symbol>] the counts' keys out of scope
      def out_of_scope(counts)
        OUT_OF_SCOPE.select { |key| counts.fetch(key, 0).to_i.positive? }
      end
    end
  end
end
