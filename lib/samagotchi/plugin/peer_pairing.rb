# frozen_string_literal: true

require "time"
require_relative "../panes"
require_relative "../paths"
require_relative "../peer_presence"

module Samagotchi
  module Plugin
    # Plugin::Peer's pairing from chi's side, no id copied (docs/peers.md,
    # Pairing; the peer-handshake mock-up's scenes 1 to 4): `/<peer> pair`,
    # a row's `pair <id8>` and `show <id8>`, `unpair`, and the unpaired
    # status card. The peer sessions here are the ones that announced
    # themselves (ctx.peers.here: claude-peer's start hook, chi peer
    # announce); a bundle whose peer never does (codex-peer: #announces?
    # false) only waits, and its peer pairs with "pair with chi". The cards
    # also list the ones of other projects (ctx.peers.elsewhere), after this
    # project's: those pair only by a row's Pair, on the user's own tap or
    # typing; nothing pairs across projects by itself. Nothing
    # here enters a prompt or a tool description (no prompt rebuild).
    module PeerPairing
      # The card `/<peer> pair` draws when several are here (its own id: the
      # status card's stays).
      HERE_CARD_SUFFIX = "-here"
      # The card's rows, the wait's included.
      MAX_ROWS = 8

      # A card's rows as they are added, each with its buttons.
      class RowList
        attr_reader :rows, :actions

        def initialize
          @rows = []
          @actions = []
        end

        def add(row, *buttons)
          @actions.concat(buttons.map { |button| button.merge(row: @rows.size) })
          @rows << row
        end

        def size = @rows.size
      end

      # Whether the peer lists itself here (its start hook): false lists
      # nothing and only waits.
      def announces? = false

      # Whether +link+'s peer is gone for good (claude-peer: its inbox socket
      # missing), so a pair ends it instead of refusing. false keeps every
      # pairing (codex-peer: a closed session still takes sends).
      def link_gone?(_link) = false

      private

      def pairing_verb(verb, rest, ctx)
        case verb
        when "pair" then rest.empty? ? pair_here(ctx) : pair_row(ctx, rest)
        when "show" then rest.empty? ? show_started(ctx) : show_row(ctx, rest)
        when "unpair" then rest.empty? ? unpair_here(ctx) : self.class::USAGE
        end
      end

      # /<peer> pair: one here pairs at once; none waits; several wait and
      # list them. An existing pairing refuses (no silent replace); one whose
      # peer is gone ends first, and the reply says so.
      def pair_here(ctx)
        return pairing_now if ctx.peers.claimed?(self.class::PEER)

        gone = end_gone_pairing(ctx)
        return paired_already(ctx) if gone == :live

        joined(gone, pair_or_wait(ctx))
      end

      def pair_or_wait(ctx)
        peer = self.class
        unless announces?
          ctx.peers.wait(peer::PEER, app: peer::APP)
          return "waiting for a #{peer::APP} session (#{wait_minutes} min): say \"pair with chi\" in #{peer::NAME} " \
                 "(#{peer::NAME} doesn't list itself here)"
        end

        here = ctx.peers.here(peer::PEER)
        return pair_with(ctx, here.first) if here.size == 1

        ctx.peers.wait(peer::PEER, app: peer::APP)
        return here_card(ctx, here) unless here.empty?

        unpaired_card(ctx) if ctx.peers.elsewhere(peer::PEER).any?
        "waiting for a #{peer::APP} session: start one in this project (#{wait_minutes} min)"
      end

      # A row's Pair (/<peer> pair <id8>): it claims the wait first. Lost
      # to a pairing made meanwhile: nothing written, it says which. No
      # wait to claim (timed out, cancelled, never): it pairs anyway. One of
      # another project pairs only when the user typed or tapped it.
      def pair_row(ctx, id8)
        entry, elsewhere = listed_entry(ctx, id8)
        return gone_line("pair", id8) unless entry
        return far_refusal if elsewhere && !ctx.user_typed?

        # Another pairing (an announce, a --here) between its claim and its
        # pair: the mark is hidden then, and pairing too would race it.
        return pairing_now if ctx.peers.claimed?(self.class::PEER)

        # Before the claim: an unpair ends the wait, its claimed mark too.
        gone = end_gone_pairing(ctx)
        joined(gone == :live ? nil : gone, pair_row_claimed(ctx, entry))
      end

      def pair_row_claimed(ctx, entry)
        peer = self.class
        ended = ctx.peers.waiting(peer::PEER)&.stale?
        claim = ctx.peers.claim(peer::PEER)
        if (link = ctx.peers.link(peer::PEER))
          ctx.peers.release(claim)
          return paired_already(ctx) if link.peer_session == entry.session

          return "#{peer::COMMAND} pair: a #{peer::NAME} just paired: #{(link.peer_session || link.from).to_s[0, 8]}"
        end

        line = pair_with(ctx, entry, claim: claim)
        ended && line.start_with?("paired with ") ? "the wait had ended; #{line.delete_suffix(": chi sends to it now")}" : line
      end

      # Pairs +entry+ from chi's side: from "<app> in <cwd> (paired from
      # chi)", its peer session named. A refused pairing gives +claim+ back.
      def pair_with(ctx, entry, claim: nil)
        peer = self.class
        paired = ctx.peers.pair(peer::PEER, address: entry.address, from: "#{peer::APP} in #{entry.cwd} (paired from chi)",
                                            peer_session: entry.session, folder: entry.cwd)
        unless paired.status == :paired
          ctx.peers.release(claim)
          return "#{peer::COMMAND} pair: #{paired.refusal}"
        end

        "paired with #{peer::APP} in #{tilde(entry.cwd)}#{titled(ctx, entry)}: chi sends to it now"
      rescue StandardError
        ctx.peers.release(claim)
        raise
      end

      # A row's Show (/<peer> show <id8>): its window, found live by its pid
      # now (nothing stored), brought to the front; only when the user
      # typed or tapped it.
      def show_row(ctx, id8)
        peer = self.class
        return "#{peer::COMMAND} show: Show brings a window to the front, so it runs only when you tap it or type it" unless ctx.user_typed?

        entry, = listed_entry(ctx, id8)
        return gone_line("show", id8) unless entry

        pane = ctx.panes.find(pid: entry.pid)
        return "#{peer::COMMAND} show: its kitty window wasn't found (it runs outside kitty, or kitty.listen_on isn't set)" unless pane

        ctx.panes.show(pane) ? nil : "#{peer::COMMAND} show: its kitty window is gone"
      end

      def unpair_here(ctx)
        peer = self.class
        ended = ctx.peers.unpair(peer::PEER)
        return "unpaired from #{peer::NAME} (its messages stay)" if ended.unpaired
        return "stopped waiting for a #{peer::APP} session" if ended.waited

        "#{peer::COMMAND} unpair: not paired"
      end

      # The pairing ended when its peer is gone (#link_gone?): the line that
      # says so; :live when it is there; nil without one.
      def end_gone_pairing(ctx)
        peer = self.class
        link = ctx.peers.link(peer::PEER) or return nil
        return :live unless link_gone?(link)

        ctx.peers.unpair(peer::PEER, why: "its inbox is gone")
        "the paired #{peer::APP} session was gone (no inbox at #{link.address}), so its pairing ended"
      end

      # "<first>; <line>", either alone, or nil (a card drawn, nothing ended).
      def joined(first, line)
        text = [first, line].compact.join("; ")
        text.empty? ? nil : text
      end

      def pairing_now
        peer = self.class
        "#{peer::COMMAND} pair: a #{peer::APP} session is pairing with this session now: #{peer::COMMAND} shows which"
      end

      def paired_already(ctx)
        peer = self.class
        link = ctx.peers.link(peer::PEER)
        with = link.from.to_s.strip.empty? ? "" : ", with #{link.from}"
        "#{peer::COMMAND} pair: paired already#{with}; unpair first (#{peer::COMMAND} unpair, or the chip's Unpair)"
      end

      def far_refusal
        peer = self.class
        "#{peer::COMMAND} pair: that #{peer::APP} session is open in another project, so it pairs only when you tap it or type it"
      end

      def gone_line(verb, id8)
        peer = self.class
        "#{peer::COMMAND} #{verb}: no #{peer::APP} session #{id8.to_s[0, 8]} here (it ended?): #{peer::COMMAND} pair lists them"
      end

      # The live one of +id8+ (its session id's first characters) and whether
      # it is of another project: [entry, elsewhere]. This project's are
      # looked up first; an id that fits two there is none, never looked up
      # elsewhere.
      # @return [Array(PeerPresence::PeerHere, Boolean), nil]
      def listed_entry(ctx, id8)
        prefix = id8.to_s.strip
        return nil if prefix.empty?

        fits = ->(entry) { entry.session.start_with?(prefix) }
        here = ctx.peers.here(self.class::PEER).select(&fits)
        found = here.empty? ? ctx.peers.elsewhere(self.class::PEER).select(&fits) : here
        found.size == 1 ? [found.first, here.empty?] : nil
      end

      # Several here (scene 2): a row per peer session, its window's title
      # first when kitty shows it (Show then), folder and age; the wait's
      # row after them, with Cancel; then the other projects'.
      def here_card(ctx, here)
        peer = self.class
        elsewhere = ctx.peers.elsewhere(peer::PEER)
        panes = panes_now
        shown = here.first(MAX_ROWS - 1)
        list = RowList.new
        shown.each { |entry| add_entry(list, entry, panes) }
        if (mark = ctx.peers.waiting(peer::PEER)) && !mark.stale?
          more = here.size > shown.size ? " (#{here.size - shown.size} more not listed)" : ""
          list.add({ title: "", sub: "Or say \"pair with chi\" in the #{peer::NAME} you mean · waiting #{minutes_left(mark)} min#{more}" },
                   cancel_action)
        end
        uncounted = add_elsewhere(list, elsewhere, panes)
        ctx.card(id: "#{peer::STATUS_CARD}#{HERE_CARD_SUFFIX}", title: "#{peer::APP} sessions here", body: uncounted.to_s,
                 rows: list.rows, actions: list.actions)
        nil
      end

      # The other projects' +entries+ after what +list+ holds: a heading,
      # then a row each, up to MAX_ROWS in all; the heading counts the rest.
      # @return [String, nil] the count alone, for the card's body, when no
      #   room is left for the heading and one row
      def add_elsewhere(list, entries, panes)
        return nil if entries.empty?

        room = MAX_ROWS - list.size - 1
        return "In other projects: #{entries.size} not listed" unless room.positive?

        more = entries.size > room ? " · #{entries.size - room} more not listed" : ""
        list.add({ title: "", sub: "In other projects#{more}" })
        entries.first(room).each { |entry| add_entry(list, entry, panes) }
        nil
      end

      # A row for +entry+ with its buttons: Show (when kitty shows its
      # window) and Pair; +primary+ (the one here: scene 1, "the session
      # with one action") Pair alone, solid.
      def add_entry(list, entry, panes, primary: false)
        peer = self.class
        pane = panes.find { |one| one.pids.include?(entry.pid) }
        id8 = entry.session[0, 8]
        buttons = []
        buttons << { label: "Show", command: "#{peer::COMMAND} show #{id8}" } if pane && !primary
        buttons << { label: "Pair", command: "#{peer::COMMAND} pair #{id8}", **(primary ? { primary: true } : {}) }
        started = "started #{started_ago(entry.at)}"
        title = pane_title(pane)
        list.add(title.empty? ? { title: tilde(entry.cwd), sub: started } : { title: title, sub: "#{tilde(entry.cwd)} · #{started}" },
                 *buttons)
      end

      # kitty's windows, read once for a card's rows (ctx.panes.find reads
      # them at each call).
      def panes_now
        Samagotchi::Panes.from_config.list
      rescue StandardError # degrade-ok: no kitty answering: the rows have no Show
        []
      end

      def pane_of(ctx, entry)
        ctx.panes.find(pid: entry.pid)
      rescue StandardError # degrade-ok: no kitty answering: the reply names no window
        nil
      end

      # The window's title when it says more than the app's name (a Claude
      # with no session title yet is "Claude Code"), else "".
      def pane_title(pane)
        title = pane&.title.to_s.strip
        title == self.class::APP ? "" : title
      end

      # " (Daily review)": the peer's window title, when kitty shows it.
      def titled(ctx, entry)
        title = pane_title(pane_of(ctx, entry))
        title.empty? ? "" : " (#{title})"
      end

      # The unpaired status card (scenes 1, 3, 4): the ones here, or that
      # none is, or the wait; then the other projects'. false when the peer
      # lists nothing (codex-peer: the old card stays).
      def unpaired_card(ctx)
        peer = self.class
        return false unless announces?

        mark = ctx.peers.waiting(peer::PEER)
        mark = nil if mark&.stale?
        elsewhere = ctx.peers.elsewhere(peer::PEER)
        # A waiting card lists this project's only beside other projects'.
        here = mark && elsewhere.empty? ? [] : ctx.peers.here(peer::PEER)
        panes = here.empty? && elsewhere.empty? ? [] : panes_now
        list = RowList.new
        actions = []
        if mark
          list.add({ title: "Waiting for a #{peer::APP} session",
                     sub: "Start one in this project and it pairs on its own · #{minutes_left(mark)} min left" }, cancel_action)
        elsif here.empty?
          none = { title: "No #{peer::APP} session is open in this project",
                   sub: "Start one yourself and it pairs, or let chi open one in kitty." }
          # On the row when more rows follow: the card's own buttons are drawn last.
          elsewhere.empty? ? (list.add(none) && actions.concat(open_actions)) : list.add(none, *open_actions)
        end
        here.first(MAX_ROWS - list.size).each { |entry| add_entry(list, entry, panes, primary: here.size == 1 && !mark) }
        uncounted = add_elsewhere(list, elsewhere, panes)
        title = here.empty? || mark ? peer::NAME : "#{peer::APP} sessions here"
        notes = [("skill: **differs from this bundle's**: #{peer::COMMAND} install-skill (Replace)" if skill_differs?(ctx)), hook_note, uncounted]
        actions << install_action unless skill_installed?(ctx)
        ctx.card(id: peer::STATUS_CARD, title: title, body: notes.compact.join("\n\n"), rows: list.rows, actions: list.actions + actions)
        true
      end

      def cancel_action = { label: "Cancel", command: "#{self.class::COMMAND} unpair" }

      def open_actions
        [{ label: "Wait for one", command: "#{self.class::COMMAND} pair", primary: true },
         { label: "Start one in kitty", command: "#{self.class::COMMAND} start" }]
      end

      def install_action = { label: "Install skill", command: "#{self.class::COMMAND} install-skill" }

      def wait_minutes = PeerPresence::WAIT_SECONDS / 60

      def minutes_left(mark)
        ends = mark.until_at or return wait_minutes
        [((ends - Time.now) / 60).ceil, 1].max
      end

      # "2 min ago", "3 h ago", "1 d ago".
      def started_ago(stamp)
        seconds = (Time.now - Time.iso8601(stamp.to_s)).to_i
        if seconds < 60 then "just now"
        elsif seconds < 3600 then "#{seconds / 60} min ago"
        elsif seconds < 86_400 then "#{seconds / 3600} h ago"
        else "#{seconds / 86_400} d ago"
        end
      rescue ArgumentError
        "a while ago"
      end
    end
  end
end
