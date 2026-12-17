# frozen_string_literal: true

require "time"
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
    # false) only waits, and its peer pairs with "pair with chi". Nothing
    # here enters a prompt or a tool description (no prompt rebuild).
    module PeerPairing
      # The card `/<peer> pair` draws when several are here (its own id: the
      # status card's stays).
      HERE_CARD_SUFFIX = "-here"
      # The card's rows, the wait's included.
      MAX_ROWS = 8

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
        return "waiting for a #{peer::APP} session: start one in this project (#{wait_minutes} min)" if here.empty?

        here_card(ctx, here)
      end

      # A row's Pair (/<peer> pair <id8>): it claims the wait first. Lost
      # to a pairing made meanwhile: nothing written, it says which. No
      # wait to claim (timed out, cancelled, never): it pairs anyway.
      def pair_row(ctx, id8)
        self.class
        entry = here_entry(ctx, id8) or return gone_line("pair", id8)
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

        entry = here_entry(ctx, id8) or return gone_line("show", id8)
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

      def gone_line(verb, id8)
        peer = self.class
        "#{peer::COMMAND} #{verb}: no #{peer::APP} session #{id8.to_s[0, 8]} here (it ended?): #{peer::COMMAND} pair lists them"
      end

      # The live one of +id8+ (its session id's first characters), or nil.
      def here_entry(ctx, id8)
        prefix = id8.to_s.strip
        return nil if prefix.empty?

        found = ctx.peers.here(self.class::PEER).select { |entry| entry.session.start_with?(prefix) }
        found.size == 1 ? found.first : nil
      end

      # Several here (scene 2): a row per peer session, its window's title
      # first when kitty shows it (Show then), folder and age; the wait's
      # row last, with Cancel.
      def here_card(ctx, here, primary: false)
        peer = self.class
        shown = here.first(MAX_ROWS - 1)
        rows = []
        actions = []
        shown.each_with_index do |entry, index|
          rows << entry_row(ctx, entry, actions, index, primary: primary && here.size == 1)
        end
        if (mark = ctx.peers.waiting(peer::PEER)) && !mark.stale?
          more = here.size > shown.size ? " (#{here.size - shown.size} more not listed)" : ""
          rows << { title: "", sub: "Or say \"pair with chi\" in the #{peer::NAME} you mean · waiting #{minutes_left(mark)} min#{more}" }
          actions << { label: "Cancel", command: "#{peer::COMMAND} unpair", row: rows.size - 1 }
        end
        ctx.card(id: "#{peer::STATUS_CARD}#{HERE_CARD_SUFFIX}", title: "#{peer::APP} sessions here", rows: rows, actions: actions)
        nil
      end

      # A row for +entry+, its buttons added to +actions+: Show (when kitty
      # shows its window) and Pair; +primary+ (the one here: scene 1, "the
      # session with one action") Pair alone, solid.
      def entry_row(ctx, entry, actions, index, primary:)
        peer = self.class
        pane = pane_of(ctx, entry)
        id8 = entry.session[0, 8]
        actions << { label: "Show", command: "#{peer::COMMAND} show #{id8}", row: index } if pane && !primary
        actions << { label: "Pair", command: "#{peer::COMMAND} pair #{id8}", row: index, **(primary ? { primary: true } : {}) }
        started = "started #{started_ago(entry.at)}"
        title = pane_title(pane)
        title.empty? ? { title: tilde(entry.cwd), sub: started } : { title: title, sub: "#{tilde(entry.cwd)} · #{started}" }
      end

      def pane_of(ctx, entry)
        ctx.panes.find(pid: entry.pid)
      rescue StandardError # degrade-ok: no kitty answering: the row has no Show (Build 1 shows no error)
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
      # none is, or the wait. false when the peer lists nothing
      # (codex-peer: the old card stays).
      def unpaired_card(ctx)
        peer = self.class
        return false unless announces?

        mark = ctx.peers.waiting(peer::PEER)
        here = mark && !mark.stale? ? [] : ctx.peers.here(peer::PEER)
        rows, actions = if mark && !mark.stale?
                          [[{ title: "Waiting for a #{peer::APP} session",
                              sub: "Start one in this project and it pairs on its own · #{minutes_left(mark)} min left" }],
                           [{ label: "Cancel", command: "#{peer::COMMAND} unpair", row: 0 }]]
                        elsif here.empty?
                          [[{ title: "No #{peer::APP} session is open in this project",
                              sub: "Start one yourself and it pairs, or let chi open one in kitty." }],
                           [{ label: "Wait for one", command: "#{peer::COMMAND} pair", primary: true },
                            { label: "Start one in kitty", command: "#{peer::COMMAND} start" }]]
                        else
                          listed = []
                          [here.first(MAX_ROWS).each_with_index.map { |entry, index| entry_row(ctx, entry, listed, index, primary: here.size == 1) },
                           listed]
                        end
        title = here.empty? ? peer::NAME : "#{peer::APP} sessions here"
        notes = [("skill: **differs from this bundle's**: #{peer::COMMAND} install-skill (Replace)" if skill_differs?(ctx)), hook_note]
        body = notes.compact.join("\n\n")
        actions << install_action unless skill_installed?(ctx)
        ctx.card(id: peer::STATUS_CARD, title: title, body: body, rows: rows, actions: actions)
        true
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
