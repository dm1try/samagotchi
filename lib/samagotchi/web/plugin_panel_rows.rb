# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../panels"

module Samagotchi
  module Web
    # The bundles' declared panels (the manifest's panels:, Panels) as rows a
    # page draws: the owner's session_bar ones ride GET
    # /api/sessions/:id/context's +panels+, a participant's participant_bar
    # ones their show's (ParticipantShow). Read from each installed bundle's
    # kept manifest (InstalledBundles::Manifest, cached by stat), so they show
    # with no worker and on every session at once; a bundle that isn't usable
    # now (refused, too new for this chi) has its panels left out. Who sees
    # which is Panels.visible over the principal's permits?. Included in App:
    # card_body_html (MessageDisplay) renders a session_bar text block as a
    # card's body; a participant_bar one stays the plain line it was declared.
    module PluginPanelRows
      # @param principal [Principal]
      # @param slot [String] one of Panels::SLOTS
      # @return [Array<Hash>] {key, bundle, name, slot, label, title, blocks},
      #   by bundle then name; a block {type: "participants"} (core's
      #   who-block) or {type: "text", html:} (session_bar) / {type: "text",
      #   text:} (participant_bar)
      def plugin_panel_rows(principal, slot:)
        InstalledBundles.standings.flat_map do |standing|
          next [] unless standing.usable?

          panels = standing.record.manifest.panels.select { |panel| panel.slot == slot }
          Panels.visible(panels, holds: principal.method(:permits?)).sort_by(&:name)
                .map { |panel| plugin_panel_row(standing.name, panel) }
        end
      end

      private

      def plugin_panel_row(bundle, panel)
        { key: "panel:#{bundle}/#{panel.name}", bundle: bundle, name: panel.name, slot: panel.slot, label: panel.label,
          title: panel.title, blocks: panel.blocks.map { |block| plugin_panel_block(panel.slot, block) } }
      end

      def plugin_panel_block(slot, block)
        return { type: "participants" } if block.participants?
        return { type: "text", text: block.text } if slot == "participant_bar"

        { type: "text", html: card_body_html(block.text) }
      end
    end
  end
end
