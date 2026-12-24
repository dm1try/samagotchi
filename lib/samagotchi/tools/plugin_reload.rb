# frozen_string_literal: true

require_relative "../tool_names"

module Samagotchi
  module Tools
    # plugin_reload: the agent's road to /reload (plan D). Thin: its
    # arguments go to the session's Plugin::AgentSwitch (the tool host's
    # Services#plugin_switch), which asks the user on a card and parks an
    # approved switch for the turn's end; its answer is the tool's text.
    class PluginReload
      NAME = ToolNames::PluginReload::NAME
      NO_SEAT = "not here: this session loads no plugins"

      def self.name = NAME

      # @param call [Hash] content: the bundle; from:, back:, to:, out:
      # @param switch [Plugin::AgentSwitch, nil]
      # @param turn [TurnContext, nil] the call's turn
      # @return [String]
      def self.call(call, switch:, turn: nil)
        return NO_SEAT unless switch

        switch.call(bundle: call[:content], from: call[:from], back: call[:back], to: call[:to], out: call[:out], turn: turn)
      end
    end
  end
end
