# frozen_string_literal: true

require "json"
require_relative "../degrade"
require_relative "../installed_bundles"
require_relative "../session_bundles"
require_relative "../session_command_catalog"

module Samagotchi
  module Web
    # The commands the owner's start page knows, where there is no session to
    # list them, as index.html's <body> data (start_commands.js reads it):
    # core's names, so a lone /help isn't called unknown, and the few it
    # offers as a first line, core's (SessionCommandCatalog.start_commands)
    # and those the bundles of a new session name (the manifest's
    # start_commands:). Read from the installed manifests at each page load;
    # one that can't be read costs the bundles' part only.
    module StartCommands
      module_function

      # @return [Hash{String => String}] the attributes, unescaped
      def body_attributes
        { "core-commands" => SessionCommandCatalog.session_names.join(" "), "start-commands" => JSON.generate(offered) }
      end

      # @return [Array<Hash>] {name:, description:, source:}, each name once
      def offered
        core = ->(out) { SessionCommandCatalog.start_commands(out).map { |name, words| { name: name, description: words, source: "core" } } }
        Degrade.call(:web, "start_commands_unreadable", fallback: core.call([])) do
          bundles = SessionBundles.new(SessionBundles.configured)
          (core.call(bundles.out) + from_bundles(bundles)).uniq { |row| row[:name] }
        end
      end

      def from_bundles(bundles)
        InstalledBundles.standings.flat_map do |standing|
          next [] if !standing.usable? || bundles.out?(standing.name)

          standing.record.manifest.start_commands.filter_map do |name, words|
            { name: name, description: words, source: standing.name } unless SessionCommandCatalog.builtin_name(name)
          end
        end
      end
    end
  end
end
