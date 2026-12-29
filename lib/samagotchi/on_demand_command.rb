# frozen_string_literal: true

require_relative "installed_bundles"
require_relative "reload_command"

module Samagotchi
  # /bundle, the bundles that are out of the session (SessionBundles;
  # config.yml's bundle.on_demand): alone, it lists them; NAME loads one,
  # which is a `/reload NAME` (ReloadCommand: the same checks, the same
  # question before a cache restart, and `/reload NAME --to HASH --yes`
  # applies it). The bundle stays in the session from then on, after a
  # restart too (Engine#reload_plugin). There is no way back out.
  class OnDemandCommand
    NAME = "/bundle"
    USAGE = "usage: #{NAME} (list the bundles that are out of this session), or #{NAME} NAME (load one)".freeze
    REFUSED = "only you load a bundle, at a chi terminal or a web tab (not chi send, an agent or a schedule); " \
              "an agent asks with the plugin_reload tool"
    CARD_REFUSED = "a button doesn't load a bundle: type #{NAME} NAME yourself".freeze

    # @param engine [Engine] #session_bundles, #plugin_runtime, and what
    #   ReloadCommand reads
    def initialize(engine:)
      @engine = engine
    end

    # @param args [String] what follows /bundle
    # @param confirm [Boolean] as ReloadCommand#run's
    # @param user_ui [Boolean] as ReloadCommand#run's
    # @return [Array(String, Symbol, Array<Symbol>, CacheConfirm::Confirm|nil)]
    #   as ReloadCommand#run's
    def run(args, confirm:, user_ui:)
      names = args.split
      return [list, :ok, [], nil] if names.empty?
      return [USAGE, :error, [], nil] if names.size > 1 || names.first.start_with?("-")
      return [REFUSED, :error, [], nil] unless user_ui
      return [CARD_REFUSED, :error, [], nil] unless confirm

      name = names.first
      runtime = @engine.plugin_runtime
      if runtime&.record(name) && !runtime.left_out?(name)
        return ["#{name} is in this session already (#{ReloadCommand::NAME} #{name} loads the version on disk)", :ok, [], nil]
      end

      ReloadCommand.new(engine: @engine).run(name, confirm: confirm, user_ui: user_ui)
    end

    private

    def list
      out = @engine.session_bundles.out
      return "no bundle is out of this session" if out.empty?

      ["out of this session (`#{NAME} NAME` loads one):", *out.map { |name| "- #{name}" }].join("\n")
    end
  end
end
