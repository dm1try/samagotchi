# frozen_string_literal: true

require "etc"
require "json"
require "shellwords"
require "time"
require_relative "../atomic_file"
require_relative "../panes"
require_relative "../plugin_session_state"
require_relative "panes"

module Samagotchi
  module Plugin
    # `/<peer> start` (docs/peers.md, Start one in kitty; the peer-handshake
    # mock-up's scenes 3 and 5): chi writes this session's wait, then opens a
    # kitty window in the session's cwd running the bundle setting
    # `start_command` (default the peer's own command), through the user's
    # login shell: with the bundle setting `open_in` pane (the default) a
    # pane next to this session's attached chi terminal, else (none, or
    # `open_in: tab`) a background tab titled `<peer> · chi <id8>`
    # (Plugin::Panes#open). claude-peer's Claude pairs
    # on its own (its start hook takes the wait); codex-peer's Codex gets a
    # first prompt, "pair with chi" (#start_prompt), which runs its skill's
    # no-id pair and so spends one Codex turn (with codex-peer's start hook,
    # the hook pairs at that first message and the skill's pair finds it
    # paired; with or without the hook, #start_needs_hook?). Only in a command the user typed or tapped (it opens a window
    # on their screen: ctx.panes.open raises otherwise); a second start while
    # the wait is open and its window is there is refused (a double tap). The
    # window's PaneRef is kept in the bundle's own session state (state.json,
    # ctx.session_dir: removed with the session), never in the mailbox, and
    # checked on each use: Panes takes a ref only on a socket kitty.listen_on
    # names, and a paired session's Show only the window its peer runs in.
    # `/<peer> show` alone brings that window to the front; the status card
    # says "started by chi" with Show while it is open, and "its kitty
    # window is closed" with Start one in kitty after. Later lines say
    # "kitty window" for a pane and a tab alike; only the start line says
    # which opened.
    module PeerStart
      STATE_KEY = "pane"
      LOCK_FILE = "start.lock"
      # How long after the launch the window is checked once more: a start
      # command that isn't found closes its window at once.
      SETTLE_SECONDS = 1.5
      # The bundle setting open_in's values (another means pane, and the
      # start line names it).
      OPEN_IN = { "pane" => :pane, "tab" => :tab }.freeze

      class << self
        # SETTLE_SECONDS, unless set (specs: 0).
        attr_writer :settle_seconds

        def settle_seconds = @settle_seconds || SETTLE_SECONDS
      end

      # The first prompt the started peer gets (codex-peer: "pair with
      # chi"); nil: none (claude-peer's hook pairs).
      def start_prompt = nil

      # Whether a started peer needs the start hook to pair (claude-peer: a
      # Claude can't pair on its own without it); codex-peer's first prompt
      # pairs with or without one.
      def start_needs_hook? = true

      private

      # /<peer> start
      def start_here(ctx)
        peer = self.class
        return "#{peer::COMMAND} start: it opens a kitty window on your screen, so it runs only when you tap it or type it" unless ctx.user_typed?
        return pairing_now if ctx.peers.claimed?(peer::PEER)

        link = ctx.peers.link(peer::PEER)
        return paired_already(ctx) if link && !link_gone?(link)

        refused = start_hook_refusal and return refused
        # Two starts at once (commands run in parallel: a double tap) take
        # turns, so the second sees the first's wait and window.
        start_lock(ctx) do
          starting = already_starting(ctx) and next starting
          gone = end_gone_pairing(ctx)
          joined(gone, open_started(ctx))
        end
      end

      # Runs the block holding this session's start lock (a flock on
      # LOCK_FILE in ctx.session_dir); without a session dir, unlocked.
      def start_lock(ctx)
        dir = ctx.session_dir(create: true)
        return yield unless dir

        File.open(File.join(dir, LOCK_FILE), File::RDWR | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          yield
        end
      end

      # Without the start hook a Claude started in kitty can't pair on its
      # own (claude-peer: settings.json has no current announce line).
      def start_hook_refusal
        return nil unless start_hook? && start_needs_hook?

        peer = self.class
        case hook_state
        when :none then "#{peer::COMMAND} start: install the start hook first (#{peer::COMMAND} install-skill)"
        when :stale then "#{peer::COMMAND} start: #{hook_note}"
        end
      end

      # A start while this session waits and the window it opened is there
      # (a double tap): the line that says so, else nil.
      def already_starting(ctx)
        peer = self.class
        mark = ctx.peers.waiting(peer::PEER)
        started = started_pane(ctx)
        return nil unless mark && !mark.stale? && started && ctx.panes.alive?(started[:ref])

        "#{peer::COMMAND} start: already starting #{started[:title]} in kitty (#{peer::COMMAND} show brings it to the front)"
      end

      # The wait (an open one kept: /<peer> pair's), then the window; a
      # window that didn't open takes back only the wait this start wrote.
      def open_started(ctx)
        peer = self.class
        open = ctx.peers.waiting(peer::PEER)
        written = ctx.peers.wait(peer::PEER, app: peer::APP) unless open && !open.stale?
        title = started_title(ctx)
        where, unknown = open_in(ctx)
        placed = nil
        begin
          ref = ctx.panes.open(command: start_argv(ctx), cwd: ctx.cwd, title: title, in: where) { |got| placed = got }
        rescue Samagotchi::Panes::Error, Plugin::Panes::NotTyped => e
          ctx.peers.stop_waiting(peer::PEER, written) if written
          return "#{peer::COMMAND} start: #{e.message}"
        end
        return closed_at_once(ctx, written) if closed_at_once?(ctx, ref)

        save_started(ctx, ref, title)
        opened_line(ctx, title, placed, unknown)
      end

      # [:pane or :tab, the setting's value when it is neither (nil
      # otherwise)] of the bundle setting open_in (unset: pane).
      def open_in(ctx)
        value = ctx.settings["open_in"].to_s.strip
        return [:pane, nil] if value.empty?

        OPEN_IN.key?(value) ? [OPEN_IN[value], nil] : [:pane, value]
      end

      # The window gone SETTLE_SECONDS after it opened (its command not found
      # in the login shell's PATH, or failing at once).
      def closed_at_once?(ctx, ref)
        delay = PeerStart.settle_seconds
        sleep(delay) if delay.positive?
        !ctx.panes.alive?(ref)
      end

      def closed_at_once(ctx, written)
        peer = self.class
        ctx.peers.stop_waiting(peer::PEER, written) if written
        shell = File.basename(login_shell)
        "#{peer::COMMAND} start: the window closed at once: check bundles.#{peer::BUNDLE}.start_command (it runs as " \
          "`#{shell} -l -c \"exec #{start_command(ctx)}\"`, so it needs that login shell's PATH)"
      end

      # What opened (Plugin::Panes::Placed: a pane, or a tab and why) and
      # what it runs; an open_in value that isn't pane or tab named first.
      def opened_line(ctx, title, placed, unknown)
        peer = self.class
        where = placed&.kind == :pane ? "a pane next to this chi" : "a background tab \"#{title}\""
        where = "#{where} (#{placed.why})" if placed&.why
        line = "opened #{where} running `#{start_command(ctx)}`"
        line = "open_in \"#{unknown}\" isn't pane or tab: #{line}" if unknown
        line = if start_prompt
                 "#{line} with the first prompt \"#{start_prompt}\" (one #{peer::NAME} turn): it pairs when #{peer::NAME} " \
                   "runs it (waiting #{wait_minutes} min)"
               else
                 "#{line}: it pairs when it starts (waiting #{wait_minutes} min)"
               end
        hint = start_hook_hint
        hint ? "#{line}; #{hint}" : line
      end

      # What the opened line adds while the start hook is there (codex-peer:
      # Codex may stop on its hook review first); nil: nothing.
      def start_review_hint = nil

      def start_hook_hint
        hint = start_review_hint or return nil
        start_hook? && hook_state == :current ? hint : nil
      end

      # The status card's Start one in kitty (codex-peer's: it says the turn
      # it spends).
      def start_action
        peer = self.class
        label = start_prompt ? "Start one in kitty (one #{peer::NAME} turn)" : "Start one in kitty"
        { label: label, command: "#{peer::COMMAND} start" }
      end

      def started_title(ctx) = "#{self.class::PEER} · chi #{ctx.session_id.to_s[0, 8]}"

      # The bundle setting start_command (a shell line: the owner may add
      # flags), else the peer's own command.
      def start_command(ctx)
        line = ctx.settings["start_command"].to_s.strip
        line.empty? ? self.class::PEER : line
      end

      # The window's argv: the user's login shell (kitty's own env may lack the
      # PATH a terminal has) exec'ing the start command, the first prompt as
      # its last word.
      def start_argv(ctx)
        line = start_command(ctx)
        line = "#{line} #{Shellwords.escape(start_prompt)}" if start_prompt
        [login_shell, "-l", "-c", "exec #{line}"]
      end

      # $SHELL, else the account's own (a worker under launchd may have no
      # $SHELL), else /bin/sh.
      def login_shell
        [ENV.fetch("SHELL", ""), account_shell].map { |shell| shell.to_s.strip }
                                              .find { |shell| shell.start_with?("/") && File.executable?(shell) } || "/bin/sh"
      end

      def account_shell
        Etc.getpwuid(Process.uid)&.shell
      rescue ArgumentError, SystemCallError
        nil
      end

      # /<peer> show alone: the window chi started, to the front.
      def show_started(ctx)
        peer = self.class
        return "#{peer::COMMAND} show: Show brings a window to the front, so it runs only when you tap it or type it" unless ctx.user_typed?

        started = started_pane(ctx)
        return "#{peer::COMMAND} show: chi started no #{peer::NAME} window here (#{peer::COMMAND} show <id8> shows one #{peer::COMMAND} pair lists)" unless started

        link = ctx.peers.link(peer::PEER)
        # Paired: only the window the paired peer runs in (a ref read back
        # from state.json is checked, never trusted).
        if link && ctx.panes.alive?(started[:ref]) && !same_window?(ctx, link, started[:ref])
          return "#{peer::COMMAND} show: the paired #{peer::NAME} doesn't run in the window chi started"
        end
        return "#{peer::COMMAND} show: its kitty window is closed (#{peer::COMMAND} start opens another)" unless ctx.panes.show(started[:ref])

        nil
      end

      # The status card's row for a pairing with the window chi started
      # (scene 5): [rows, actions], or nil when chi started none, or the
      # pairing isn't with it.
      def started_rows(ctx, link)
        peer = self.class
        started = started_pane(ctx) or return nil
        return nil unless started_pairing?(link, started)

        if ctx.panes.alive?(started[:ref])
          return nil unless same_window?(ctx, link, started[:ref])

          [[{ title: "Paired · started by chi", sub: "#{started[:title]} · last heard #{last_heard(ctx, link)}" }],
           [{ label: "Show", command: "#{peer::COMMAND} show", row: 0, primary: true },
            { label: "Unpair", command: "#{peer::COMMAND} unpair", row: 0 }]]
        elsif link_gone?(link)
          [[{ title: "Its kitty window is closed",
              sub: "That #{peer::NAME} ended. Start another, or wait for one you start yourself." }],
           [{ label: "Start one in kitty", command: "#{peer::COMMAND} start", row: 0, primary: true },
            { label: "Unpair", command: "#{peer::COMMAND} unpair", row: 0 }]]
        end
      rescue StandardError # degrade-ok: kitty not answering: the card without its started row
        nil
      end

      # Paired since chi started the window (a pairing older than it is another).
      def started_pairing?(link, started)
        Time.iso8601(link.paired_at.to_s) >= Time.iso8601(started[:at].to_s) - 5
      rescue ArgumentError
        false
      end

      # The paired peer runs in that window: its pid (the start hook's
      # announce) in it; a peer that lists nothing (codex-peer) can't be told
      # apart, so the window being open is enough.
      def same_window?(ctx, link, ref)
        entry = ctx.peers.here(self.class::PEER).find { |here| here.session == link.peer_session }
        return !announces? unless entry

        ctx.panes.find(pid: entry.pid)&.key == ref.key
      end

      def last_heard(ctx, link)
        started_ago(ctx.peers.last_message(self.class::PEER)&.at || link.paired_at)
      end

      # {ref:, title:, at:} of the window chi started (a pane or a tab), or
      # nil.
      def started_pane(ctx)
        data = read_state(ctx)[STATE_KEY]
        ref = Samagotchi::Panes::PaneRef.from_h(data) or return nil
        { ref: ref, title: data["title"].to_s, at: data["at"].to_s }
      end

      def save_started(ctx, ref, title)
        path = state_path(ctx, create: true) or return
        state = read_state(ctx).merge(STATE_KEY => ref.to_h.merge("title" => title, "at" => Time.now.utc.iso8601))
        AtomicFile.write(path, "#{JSON.generate(state)}\n")
      rescue SystemCallError => e
        ctx.log.warn("peer_start_not_saved", error: e.message)
      end

      def read_state(ctx)
        path = state_path(ctx, create: false)
        data = path && File.file?(path) ? JSON.parse(File.read(path)) : {}
        data.is_a?(Hash) ? data : {}
      rescue JSON::ParserError, SystemCallError
        {}
      end

      def state_path(ctx, create:)
        dir = ctx.session_dir(create: create) or return nil
        File.join(dir, PluginSessionState::STATE_FILE)
      end
    end
  end
end
