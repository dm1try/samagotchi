# frozen_string_literal: true

require_relative "../panes"
require_relative "../user_typed"

module Samagotchi
  module Plugin
    # ctx.panes (docs/plugins.md, Panes): the kitty windows agents run in,
    # read-only (Samagotchi::Panes, its config read at each call). #find a
    # pid's window and its title; #show brings it to the front, which moves
    # the user's screen, so only in a command a person typed at a UI
    # (UserTyped: never a tool call or chi send).
    class Panes
      # Show from anything but a command the user typed.
      class NotTyped < StandardError; end

      # @return [Samagotchi::Panes::Pane, nil] the window +pid+ runs in
      def find(pid:) = Samagotchi::Panes.from_config.find(pid: pid)

      # @return [Boolean] whether kitty showed it (false: the window is gone)
      # @raise [NotTyped] not in a command the user typed
      def show(pane)
        raise NotTyped, "Show brings a window to the front, so it runs only when you tap it or type it" unless UserTyped.typed?

        Samagotchi::Panes.from_config.show(pane)
      end
    end
  end
end
