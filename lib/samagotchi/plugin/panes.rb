# frozen_string_literal: true

require_relative "../panes"
require_relative "../user_typed"

module Samagotchi
  module Plugin
    # ctx.panes (docs/plugins.md, Panes): the kitty windows agents run in
    # (Samagotchi::Panes, its config read at each call). #find a pid's
    # window and its title; #alive? whether a window #open made is still
    # there. #show brings one to the front, #open opens a background tab
    # and #paste types into one: they act as the user on their screen, so
    # only in a command a person typed at a UI (UserTyped: never a tool
    # call or chi send).
    class Panes
      # Show, open or paste from anything but a command the user typed.
      class NotTyped < StandardError; end

      # @return [Samagotchi::Panes::Pane, nil] the window +pid+ runs in
      def find(pid:) = Samagotchi::Panes.from_config.find(pid: pid)

      # @return [Boolean] whether kitty showed it (false: the window is gone)
      # @raise [NotTyped] not in a command the user typed
      def show(pane)
        raise NotTyped, "Show brings a window to the front, so it runs only when you tap it or type it" unless UserTyped.typed?

        Samagotchi::Panes.from_config.show(pane)
      end

      # A background kitty tab running +command+ (argv) in +cwd+, titled
      # +title+.
      # @return [Samagotchi::Panes::PaneRef]
      # @raise [NotTyped] not in a command the user typed
      # @raise [Samagotchi::Panes::Error] no kitty answers (Unavailable), or it didn't open it
      def open(command:, cwd:, title:)
        raise NotTyped, "it opens a kitty tab on your screen, so it runs only when you tap it or type it" unless UserTyped.typed?

        Samagotchi::Panes.from_config.open(command: command, cwd: cwd, title: title)
      end

      # Whether +ref+'s window is still there.
      def alive?(ref) = Samagotchi::Panes.from_config.alive?(ref)

      # Pastes +text+ into +ref+'s window, then Enter when +enter+.
      # @return [Boolean] whether kitty took it (false: the window is gone)
      # @raise [NotTyped] not in a command the user typed
      def paste(ref, text, enter: true)
        raise NotTyped, "it types into a window on your screen, so it runs only when you tap it or type it" unless UserTyped.typed?

        Samagotchi::Panes.from_config.paste(ref, text, enter: enter)
      end
    end
  end
end
