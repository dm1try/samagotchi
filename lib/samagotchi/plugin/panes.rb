# frozen_string_literal: true

require_relative "../panes"
require_relative "../user_typed"

module Samagotchi
  module Plugin
    # ctx.panes (docs/plugins.md, Panes): the kitty windows agents run in
    # (Samagotchi::Panes, its config read at each call). #find a pid's
    # window and its title; #alive? whether a window #open made is still
    # there. #show brings one to the front, #open opens a pane next to
    # this session's attached chi terminal or a background tab, and #paste
    # types into one: they act as the user on their screen, so only in a
    # command a person typed at a UI (UserTyped: never a tool call or chi
    # send).
    class Panes
      # Show, open or paste from anything but a command the user typed.
      class NotTyped < StandardError; end

      # What #open opened: +kind+ :pane (a window next to this session's
      # chi terminal) or :tab (a background tab), and +why+ a tab when a
      # pane was asked for (nil otherwise), in words for the user.
      Placed = Data.define(:kind, :why)

      # The words of Placed#why.
      NO_TERMINAL = "no chi terminal of this session in kitty"
      STACKED = "this chi's kitty tab is in the stack layout, which would hide it"
      SPLIT_FAILED = "kitty couldn't open it next to this chi"

      # @param session_id [String, nil] the session whose attached terminal
      #   a pane opens next to (Samagotchi::Panes::SESSION_VAR)
      def initialize(session_id: nil)
        @session_id = session_id
      end

      # @return [Samagotchi::Panes::Pane, nil] the window +pid+ runs in
      def find(pid:) = Samagotchi::Panes.from_config.find(pid: pid)

      # @return [Boolean] whether kitty showed it (false: the window is gone)
      # @raise [NotTyped] not in a command the user typed
      def show(pane)
        raise NotTyped, "Show brings a window to the front, so it runs only when you tap it or type it" unless UserTyped.typed?

        Samagotchi::Panes.from_config.show(pane)
      end

      # A kitty window running +command+ (argv) in +cwd+: with +in+ :tab
      # (the default) a background tab titled +title+; with :pane a window
      # next to this session's attached chi TUI (the window it marked,
      # Samagotchi::Panes#find_var), in its tab, else a background tab: no
      # such window, its tab in the stack layout, or kitty refusing the
      # launch next to it (never after a launch that timed out: it may
      # still open). Yields a Placed, when given a block, for the words.
      # @return [Samagotchi::Panes::PaneRef]
      # @raise [ArgumentError] +in+ isn't :pane or :tab
      # @raise [NotTyped] not in a command the user typed
      # @raise [Samagotchi::Panes::Error] no kitty answers (Unavailable), or it didn't open it
      def open(command:, cwd:, title:, in: :tab)
        where = binding.local_variable_get(:in)
        raise ArgumentError, "in: is :pane or :tab, not #{where.inspect}" unless %i[pane tab].include?(where)
        raise NotTyped, "it opens a kitty window on your screen, so it runs only when you tap it or type it" unless UserTyped.typed?

        panes = Samagotchi::Panes.from_config
        ref, placed = where == :pane ? beside_chi(panes, command, cwd, title) : nil
        ref ||= panes.open(command: command, cwd: cwd, title: title)
        yield(placed || Placed.new(kind: :tab, why: nil)) if block_given?
        ref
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

      private

      # [ref, Placed] of a pane next to the session's chi TUI, or [nil,
      # Placed] (a tab, and why) when it can't be.
      def beside_chi(panes, command, cwd, title)
        chi = panes.find_var(Samagotchi::Panes::SESSION_VAR, @session_id) if @session_id
        return [nil, Placed.new(kind: :tab, why: NO_TERMINAL)] unless chi
        return [nil, Placed.new(kind: :tab, why: STACKED)] if chi.tab_layout == "stack"

        [panes.open(command: command, cwd: cwd, title: title, next_to: chi), Placed.new(kind: :pane, why: nil)]
      rescue Samagotchi::Panes::SplitFailed
        [nil, Placed.new(kind: :tab, why: SPLIT_FAILED)]
      end
    end
  end
end
