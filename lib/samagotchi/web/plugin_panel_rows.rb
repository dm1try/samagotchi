# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../panels"
require_relative "../session_chips"
require_relative "../plugin/panel_words"

module Samagotchi
  module Web
    # The bundles' declared panels (the manifest's panels:, Panels) as rows a
    # page draws: the owner's session_bar ones ride GET
    # /api/sessions/:id/context's +panels+, a participant's participant_bar
    # ones their show (ParticipantShow). Read from each installed bundle's
    # kept manifest (InstalledBundles::Manifest, cached by stat), so they show
    # with no worker and on every session at once; a bundle that isn't usable
    # now (refused, too new for this chi) has its panels left out, and so is
    # a panel with an older manifest's participants block (Panels: drawn
    # nowhere). Who sees which is Panels.visible over the principal's
    # permits?. Included in App: card_body_html (MessageDisplay) renders a
    # session_bar text block as a card's body; a participant_bar one stays
    # the plain line it was declared.
    #
    # A view: panel's row carries the words its bundle said (ctx.panels,
    # Plugin::PanelWords: the session's panels.json) only while the session's
    # worker is live; else the manifest's label, no dot, rev 0.
    module PluginPanelRows
      # @param principal [Principal]
      # @param slot [String] one of Panels::SLOTS
      # @param session_id [String, nil] the session whose words a view
      #   panel's row takes (GET …/context's; none: the manifest's alone)
      # @return [Array<Hash>] by bundle then name: {key, bundle, name, slot,
      #   label, title, blocks} for a text panel, a block {type: "text", html:}
      #   (session_bar) or {type: "text", text:} (participant_bar); {key,
      #   bundle, name, slot, label, title, view, version, tip, dot, dot_until,
      #   state, rev} for a view panel
      def plugin_panel_rows(principal, slot:, session_id: nil)
        words = nil
        InstalledBundles.standings.flat_map do |standing|
          next [] unless standing.usable?

          manifest = standing.record.manifest
          panels = manifest.panels.select { |panel| panel.slot == slot }
          Panels.visible(panels, holds: principal.method(:permits?)).sort_by(&:name).map do |panel|
            next plugin_panel_row(standing.name, panel) unless panel.view

            words ||= panel_words(session_id)
            view_panel_row(standing.name, panel, manifest.version, words.dig(standing.name, panel.name))
          end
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

      # +said+: the bundle's words for the panel ({"label", "title", "dot",
      # "dot_until", "state", "rev"}), nil for none or no live worker.
      def view_panel_row(bundle, panel, version, said)
        row = { key: "panel:#{bundle}/#{panel.name}", bundle: bundle, name: panel.name, slot: panel.slot, label: panel.label,
                title: panel.title, view: panel.view, version: version, tip: nil, dot: nil, dot_until: nil, state: nil, rev: 0 }
        return row unless said

        row.merge(label: said["label"] || panel.label, tip: said["title"], dot: said["dot"], dot_until: said["dot_until"],
                  state: said["state"], rev: said["rev"].is_a?(Integer) ? said["rev"] : 0)
      end

      # The session's panel words, every bundle's, while its worker is live
      # (a worker removes the file as it starts: an earlier run's words are
      # never this run's); {} otherwise.
      def panel_words(session_id)
        return {} if session_id.nil? || !worker_link(session_id).live?

        SessionChips.read(session_id, state_dir: default_state_dir, file: Plugin::PanelWords::FILE)
      end
    end
  end
end
