# frozen_string_literal: true

require_relative "../session_chips"
require_relative "../installed_bundles"

module Samagotchi
  module Web
    # The bundles' own chips (ctx.chips, SessionChips) as GET
    # /api/sessions/:id/context's +chips+: the web draws them after the peer
    # chips and the sources (plugin_chip.js). Read from the session's folder,
    # so they show with no worker running. A bundle that isn't usable now
    # (uninstalled, refused, too new for this chi), or is out of the session,
    # has its chips left out.
    # Included in App: card_body_html (MessageDisplay) renders a chip's body
    # as a card's.
    module PluginChipRows
      # @param bundles [SessionBundles] which are out of the session
      # @return [Array<Hash>] {key, bundle, name, label, state, dot, title,
      #   at, body_html, actions}, by bundle then as the bundle set them
      def plugin_chip_rows(id, bundles:)
        SessionChips.read(id, state_dir: default_state_dir).flat_map do |bundle, chips|
          next [] if bundles.out?(bundle) || !InstalledBundles.standing(bundle)&.usable?

          chips.map { |name, chip| plugin_chip_row(bundle, name, chip) }
        end
      rescue SessionPaths::InvalidId
        []
      end

      private

      def plugin_chip_row(bundle, name, chip)
        actions = Array(chip["actions"]).select { |action| action.is_a?(Hash) }
                                        .map { |action| action.slice("label", "command", "url", "primary") }
        { key: "chip:#{bundle}/#{name}", bundle: bundle, name: name, label: chip["label"].to_s,
          state: chip["state"].to_s, dot: chip["dot"] == true, title: chip["title"], at: chip["at"],
          body_html: card_body_html(chip["body"].to_s), actions: actions }
      end
    end
  end
end
