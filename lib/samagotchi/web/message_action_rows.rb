# frozen_string_literal: true

require_relative "../config"
require_relative "../installed_bundles"
require_relative "../message_actions"
require_relative "../session_command_catalog"

module Samagotchi
  module Web
    # The bundles' buttons on an answer (the manifest's message_actions:,
    # MessageActions) as GET /api/sessions/:id/context's +message_actions+:
    # the page draws them in the row under each finished answer
    # (message_actions.js). Read from the installed manifests, as the panels
    # (PluginPanelRows), so they show with no worker and no plugin loaded; a
    # bundle that isn't usable now has none. Left out too: a button whose
    # command is one of chi's own, what web.hidden_message_actions hides, and
    # the buttons of a bundle that is out of the session.
    # Included in App.
    module MessageActionRows
      HIDDEN = "web.hidden_message_actions"
      # The privilege POST …/command asks for: who can't run it gets no button.
      PRIVILEGE = :session_controls

      # @param principal [Principal]
      # @param bundles [SessionBundles] which are out of the session
      # @return [Array<Hash>] by bundle, each one's in its manifest's order:
      #   {key, bundle, name, on, label, title, command}
      def message_action_rows(principal, bundles:)
        return [] unless principal.permits?(PRIVILEGE)

        hidden = MessageActionRows.hidden
        return [] if hidden.include?("all")

        InstalledBundles.standings.flat_map do |standing|
          next [] if !standing.usable? || bundles.out?(standing.name) || hidden.include?(standing.name)

          standing.record.manifest.message_actions.filter_map do |action|
            next if hidden.include?("#{standing.name}/#{action.name}") || SessionCommandCatalog.builtin_name(action.command)

            { key: "action:#{standing.name}/#{action.name}", bundle: standing.name, name: action.name, on: action.on,
              label: action.label, title: action.title, command: action.command }
          end
        end
      end

      # web.hidden_message_actions now: a bundle ("btw"), one button
      # ("btw/aside") or "all"; a name that matches nothing hides nothing.
      # @return [Array<String>]
      def self.hidden = Config.get(HIDDEN).to_s.split("|").map(&:strip).reject(&:empty?)
    end
  end
end
