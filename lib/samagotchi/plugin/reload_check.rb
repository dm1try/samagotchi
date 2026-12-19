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
      # Api#counts keys a reloadable plugin has none of: the kinds that
      # cannot reload. Empty: every kind swaps (Plugin::Swap). Kept (owner,
      # audit r27) as the ratchet's list (reload_kinds_ratchet_spec): a new
      # kind that cannot swap yet goes here, so a plugin with it is refused.
      OUT_OF_SCOPE = [].freeze

      # The answer: +kind+ :ok, or the Reload::Outcome kind step 1 refuses
      # with (:reserved, :unknown, :removed, :refused, :no_plugin, :guard,
      # :not_at_start, :out_of_scope, :out_installed), +detail+ as that
      # Outcome's (the verdict's text, :failed_at_start, the counts' keys;
      # :out_installed's :trial when a test version of it runs; :removed's
      # :out when --out takes it out, else :guard or the counts' keys); with
      # no form, :out_only for a plugin uninstalled since that only --out
      # reaches (plan J2); +start_failures+ the failure lines the bundle's
      # plugin left at the start (:ok only); +since+ an :ok or a :guard for a
      # bundle installed after the start (nothing of it ran, no start line).
      Verdict = Data.define(:kind, :detail, :start_failures, :since) do
        def initialize(kind:, detail: nil, start_failures: [], since: false)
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
      # @param form [Symbol, nil] the reload asked for (:installed, :from,
      #   :back, :to, :out); nil: may one start at all (Runtime#state)
      # @param kept [Boolean] this worker kept a version of the bundle
      # @return [Verdict]
      def call(bundle, running:, standing:, failures:, guard_failures: nil, form: nil, kept: false)
        # chi's own names (Loader::RESERVED_NAMES): never a plugin's.
        return Verdict.new(kind: :reserved) if Loader.reserved?(bundle)
        return not_on_disk(bundle, running, failures, guard_failures, form, kept) unless standing
        # An installed plugin is not taken out on the fly.
        return Verdict.new(kind: :out_installed, detail: (:trial if test_load?(running))) if form == :out

        start_failures = failure_lines(failures, bundle)
        return Verdict.new(kind: :refused, detail: standing.refusal.text) if standing.unreadable?
        return Verdict.new(kind: :no_plugin) unless standing.record.plugin
        # A required plugin's start failure is a guardrail line, not a plugin one.
        if running.nil? && guard_failures && !failure_lines(guard_failures, bundle).empty?
          return Verdict.new(kind: :guard, detail: :failed_at_start)
        end

        # Installed after the start (plan J2): plain /reload NAME loads it,
        # and so does a question's apply line (--to HASH --yes, kept bytes).
        since = running.nil? && start_failures.empty?
        return Verdict.new(kind: :not_at_start) if since && !installed_form?(form, kept)

        keys = running ? out_of_scope(running.counts) : []
        return Verdict.new(kind: :out_of_scope, detail: keys) unless keys.empty?
        return Verdict.new(kind: :guard, since: since) if running&.guard || standing.record.manifest.plugin_required
        return Verdict.new(kind: :declined, detail: running.no_reload) if running&.no_reload && !(form == :out && test_load?(running))

        Verdict.new(kind: :ok, start_failures: start_failures, since: since)
      end

      # The forms that load a bundle installed after the start: plain
      # /reload NAME (and the state's ask, no form), and a kept version.
      def installed_form?(form, kept) = form.nil? || form == :installed || (kept && %i[back to].include?(form))

      # A bundle with no standing on disk (plan J1): a new test bundle, or
      # one this worker loaded from a folder (a test load, or a trial whose
      # bundle was uninstalled since), whose running record the guard and
      # scope checks read. A plugin that came from the start or an install
      # and was uninstalled since (#uninstalled, plan J2) only goes out. An
      # :ok carries the name's start failure lines, which the switch forgets
      # (a test bundle under a name whose plugin failed at the start).
      def not_on_disk(bundle, running, failures, guard_failures, form, kept)
        # A required plugin's start failure for that name: a guard, as today.
        if running.nil? && !failure_lines(guard_failures, bundle).empty?
          return Verdict.new(kind: :guard, detail: :failed_at_start)
        end

        start_failures = failure_lines(failures, bundle)
        if running.nil? && (form == :from || (kept && %i[back to].include?(form)))
          return Verdict.new(kind: :ok, start_failures: start_failures)
        end
        return Verdict.new(kind: :unknown) if running.nil?
        return uninstalled(running, form) unless test_load?(running)

        keys = out_of_scope(running.counts)
        return Verdict.new(kind: :out_of_scope, detail: keys) unless keys.empty?
        return Verdict.new(kind: :guard) if running.guard
        return Verdict.new(kind: :declined, detail: running.no_reload) if running.no_reload && form != :out

        # Plain /reload NAME loads what is installed: there is none.
        return Verdict.new(kind: :unknown) if form == :installed

        Verdict.new(kind: :ok, start_failures: start_failures)
      end

      # A plugin from the start or an install, uninstalled since (plan J2):
      # --out takes it out when it is in the first scope and not a guard;
      # every other form stays :removed, with :out as its detail then (the
      # answer names --out), else why it stays until a restart. With no
      # form (the state's ask): :out_only.
      def uninstalled(running, form)
        keys = out_of_scope(running.counts)
        why = if !keys.empty? then keys
              elsif running.guard then :guard
              end
        return Verdict.new(kind: :removed, detail: why) if why
        return Verdict.new(kind: :ok) if form == :out
        return Verdict.new(kind: :out_only) if form.nil?

        Verdict.new(kind: :removed, detail: :out)
      end

      # Whether +running+ (a LoadRecord) came from a bundle folder.
      def test_load?(running) = running&.origin&.kind == :folder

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
