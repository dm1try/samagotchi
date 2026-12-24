# frozen_string_literal: true

require "fileutils"
require_relative "helper_launch"
require_relative "memory_bundle/source"
require_relative "session"
require_relative "version"

module Samagotchi
  # One line at the first interactive start of a new chi version (a
  # terminal, chi web) when something chi update would update is behind:
  # "chi 0.3.1: 2 bundles and the desktop helper can be updated: chi update".
  # Noted once per version in $XDG_STATE_HOME/samagotchi/update_noted,
  # whether or not anything was behind. No network; nothing is changed (the
  # system bundle syncs itself at every start).
  module UpdateHint
    NOTED_FILE = "update_noted"

    module_function

    # Only a person starting chi at a terminal: not -p or --non-interactive
    # (a script), not a checkout (git pull updates it), never a worker
    # (workers don't start through bin/chi's launch).
    def wanted?(prompt:, non_interactive:, tty:, installed:)
      !!(tty && installed && !prompt && !non_interactive)
    end

    # @param helper [#stale?, nil] the desktop helper (nil off macOS)
    # @return [String, nil] the line shown, if any
    def show(io: $stderr, env: ENV, version: VERSION, helper: default_helper(env),
             shipped_dir: MemoryBundle::SourceNormalizer::SHIPPED_DIR)
      path = File.join(File.dirname(Session.default_state_dir(env: env)), NOTED_FILE)
      noted = File.exist?(path) ? File.readlines(path, chomp: true) : []
      return nil if noted.include?(version)

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{version}\n", mode: "a")
      line = message(version, shipped_dir: shipped_dir, helper: helper)
      io.puts(line) if line
      line
    rescue StandardError
      nil
    end

    def message(version, shipped_dir:, helper:)
      require_relative "memory_bundle/shipped_update"

      # A retry that would merge is an update too; one that only records a reason isn't.
      bundles = MemoryBundle::ShippedUpdate.plan(shipped_dir: shipped_dir).count do |r|
        r.status == :would_update || (r.status == :would_merge && r.merged.any?)
      end
      parts = []
      parts << (bundles == 1 ? "1 bundle" : "#{bundles} bundles") if bundles.positive?
      parts << "the desktop helper" if helper&.stale?
      return nil if parts.empty?

      "chi #{version}: #{parts.join(" and ")} can be updated: chi update"
    end

    # The helper whose chi reads this chi's config dir: an isolated run
    # (XDG_CONFIG_HOME elsewhere) never hints about the real one.
    def default_helper(env)
      return nil unless HelperLaunch.supported?

      helper = HelperLaunch.new(env: env, sources_dir: HelperLaunch.bundle_sources)
      helper.reads_this_config? ? helper : nil
    end
  end
end
