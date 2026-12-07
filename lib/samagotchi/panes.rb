# frozen_string_literal: true

require "open3"
require_relative "config"
require_relative "panes/kitty"

module Samagotchi
  # Panes: where an agent's own UI runs (a kitty window) and where the human
  # can walk in. A pane carries no peer message. #list, #find a pid's
  # window, #find_var the window a session's attached TUI marked, #show it
  # (focus-window), #open a background tab or a window next to another
  # running a command, #alive? and #paste into it: show, open and paste act as the
  # user on their screen, so ctx.panes runs them only under the user-typed
  # seam (Plugin::Panes, UserTyped). One
  # driver, kitty, through `kitty @ --to unix:<socket>`, with kitty's own
  # KITTY_* variables taken out of its env (as the desktop helper's
  # KittyRunner#kittyEnv does: a worker started from a kitty window must
  # not talk to that one, nor fill in the ${KITTY_PID} kitty keeps
  # literal). kitty.listen_on and kitty.binary are read when used
  # (Config.get is live). No kitty (listen_on unset, not running, the pid
  # in no window): nothing found, no error; #open raises the one
  # Unavailable. See docs/internals/panes.md.
  class Panes
    # A window: its +driver+ ("kitty"), +key+ (`<socket>#<window id>`),
    # +title+ (cleaned), +cwd+, the +pids+ of its foreground processes, its
    # user +vars+ (name => value), its tab's +tab_layout+ ("fat",
    # "splits", "stack"…; "" when ls names none) and +tab_focused+ (its
    # tab is the focused OS window's active one).
    Pane = Data.define(:driver, :key, :title, :cwd, :pids, :vars, :tab_layout, :tab_focused)

    # A window #open made: what a caller keeps to show, check or paste
    # into it later (claude-peer keeps it in its own session state, never in
    # the mailbox, which any local process may write).
    PaneRef = Data.define(:driver, :key) do
      def to_h = { "driver" => driver, "key" => key }

      # nil unless +data+ is a ref's hash with a key Kitty.parse takes.
      def self.from_h(data)
        return nil unless data.is_a?(Hash) && data["driver"] == "kitty" && Kitty.parse(data["key"])

        new(driver: "kitty", key: data["key"])
      end
    end

    # What #open raises: the message says why, for the user.
    class Error < StandardError; end

    # No kitty answers: the one refusal of every pane that would open.
    class Unavailable < Error
      def initialize(msg = "kitty isn't running or `kitty.listen_on` isn't set") = super
    end

    # A launch next to a window that kitty refused (exited non-zero: the
    # window gone since the ls, a kitty without --next-to, anything): a
    # caller may open a tab instead. Never raised for a timeout (a slow
    # launch may still open its window).
    class SplitFailed < Error
      def initialize(msg = "kitty didn't open the window next to it") = super
    end

    # The user var an attached TUI (TerminalUI::AttachLauncher) sets on its
    # own kitty window: "<session id>:<the TUI's pid>" (.session_mark).
    SESSION_VAR = "chi_session"

    # SESSION_VAR's value for +session_id+'s TUI running as +pid+.
    def self.session_mark(session_id, pid) = "#{session_id}:#{pid}"

    LS_SECONDS = 2
    SHOW_SECONDS = 5
    # A launch that takes long may still open its tab: it isn't killed at
    # SHOW_SECONDS, so a slow kitty doesn't leave a tab no ref names.
    LAUNCH_SECONDS = 15

    # Panes as the config says now.
    def self.from_config(env: ENV)
      new(listen_on: Config.get("kitty.listen_on"), binary: Config.get("kitty.binary"), env: env.to_h)
    end

    def initialize(listen_on:, binary:, env:)
      @listen_on = listen_on
      @binary = binary.to_s
      @env = env.to_h.reject { |key, _| key.start_with?("KITTY_") }
    end

    # Every window of every live kitty listen_on names, in socket order.
    # @return [Array<Pane>]
    def list
      Kitty.sockets(@listen_on, @env).flat_map do |socket|
        out, ok = kitty(socket, ["ls"], LS_SECONDS)
        ok ? Kitty.panes(out, socket) : []
      end
    end

    # The window whose foreground processes include +pid+ (membership:
    # never the window's own pid, a login wrapper or a launcher's sh sits
    # in between), or nil.
    # @return [Pane, nil]
    def find(pid:)
      return nil unless pid.is_a?(Integer) && pid.positive?

      list.find { |pane| pane.pids.include?(pid) }
    end

    # The window whose user var +name+ is "<+id+>:<pid>" (.session_mark)
    # while that pid is still among its foreground processes (a TUI killed
    # hard leaves its mark on a window that may run a shell now: never
    # that one); the focused tab's first, else the first; nil for none.
    # @return [Pane, nil]
    def find_var(name, id)
      return nil if id.to_s.empty?

      pattern = /\A#{Regexp.escape(id.to_s)}:(\d+)\z/
      marked = list.select do |pane|
        found = pattern.match(pane.vars[name.to_s].to_s)
        found && pane.pids.include?(Integer(found[1], 10))
      end
      marked.find(&:tab_focused) || marked.first
    end

    # Brings +pane+'s window to the front (its tab, its OS window).
    # @return [Boolean] whether kitty did (false: the window is gone)
    def show(pane)
      socket, id = known(pane)
      return false unless socket

      _, ok = kitty(socket, ["focus-window", "--match", "id:#{id}"], SHOW_SECONDS)
      ok
    end

    # Opens a background tab (launch --type=tab --keep-focus: a tab only,
    # an os-window's --keep-focus doesn't keep it) running +command+ (argv)
    # in +cwd+, its tab titled +title+, in the kitty whose OS window is
    # focused, else the one started last (Kitty.target). With +next_to+ (a
    # Pane), a window in that pane's tab instead, on its own socket
    # (#open_next_to); +title+ is then unused (no --title: it would freeze
    # the title the command sets).
    # @return [PaneRef]
    # @raise [Unavailable] no kitty answers
    # @raise [SplitFailed] kitty refused the window next to +next_to+
    # @raise [Error] kitty didn't open it
    def open(command:, cwd:, title:, next_to: nil)
      argv = Array(command).map(&:to_s)
      raise ArgumentError, "no command to open" if argv.empty? || argv.first.empty?
      return open_next_to(next_to, argv, cwd) if next_to

      lists = Kitty.sockets(@listen_on, @env).filter_map do |socket|
        out, ok = kitty(socket, ["ls"], LS_SECONDS)
        [socket, out] if ok
      end
      socket = Kitty.target(lists) or raise Unavailable

      out, ok = kitty(socket, ["launch", "--type=tab", "--keep-focus", "--cwd", cwd.to_s, "--tab-title", title.to_s, *argv],
                      LAUNCH_SECONDS)
      id = Integer(out.to_s.strip, 10, exception: false)
      raise Error, "kitty didn't open the tab" unless ok && id

      PaneRef.new(driver: "kitty", key: "#{socket}##{id}")
    end

    # Whether +ref+'s window is still there (`ls --match id:N` on its socket).
    def alive?(ref)
      socket, id = known(ref)
      return false unless socket

      _, ok = kitty(socket, ["ls", "--match", "id:#{id}"], LS_SECONDS)
      ok
    end

    # Pastes +text+ into +ref+'s window as one bracketed paste (the
    # helper's KittyRunner#send: send-text reports nothing for a gone
    # window, so #alive? first), then presses Enter when +enter+.
    # @return [Boolean] whether kitty took it (false: the window is gone)
    def paste(ref, text, enter: true)
      return false unless alive?(ref)

      socket, id = known(ref)
      match = ["--match", "id:#{id}"]
      _, ok = kitty(socket, ["send-text", *match, "--bracketed-paste=disable", "--stdin"], SHOW_SECONDS,
                    stdin: Kitty.bracketed(text))
      return false unless ok
      return true unless enter

      kitty(socket, ["send-key", *match, "enter"], SHOW_SECONDS).last
    end

    private

    # launch --type=window in +pane+'s tab (--match window_id: picks that
    # tab: over remote control kitty ignores --next-to outside the target
    # tab, the active one by default), next to it (--next-to id:), in a
    # split when the tab's layout is splits, else the layout's slot after
    # it (neighbor), keeping the focus. On +pane+'s own socket, checked as
    # any ref is (#known).
    def open_next_to(pane, argv, cwd)
      socket, id = known(pane)
      raise SplitFailed unless socket

      location = pane.tab_layout == "splits" ? "split" : "neighbor"
      out, status = run(socket, ["launch", "--type=window", "--match", "window_id:#{id}", "--next-to", "id:#{id}",
                                 "--location=#{location}", "--keep-focus", "--cwd", cwd.to_s, *argv], LAUNCH_SECONDS)
      raise SplitFailed if status == :failed

      window = Integer(out.to_s.strip, 10, exception: false)
      raise Error, "kitty didn't open the window" unless status == :ok && window

      PaneRef.new(driver: "kitty", key: "#{socket}##{window}")
    end

    # [socket, window id] of +ref+ (a Pane or a PaneRef) when its socket is
    # one of listen_on's own (Kitty.sockets), else nil: a ref read back from
    # a file (a bundle's state.json, which chi's own tools can write) never
    # aims kitty @ at a socket kitty.listen_on doesn't name.
    def known(ref)
      socket, id = Kitty.parse(ref&.key)
      return nil unless socket && ref.driver == "kitty" && Kitty.sockets(@listen_on, @env).include?(socket)

      [socket, id]
    end

    # [stdout, success] of `kitty @ --to unix:<socket> <args>`, killed past
    # +seconds+; +stdin+ written to it first.
    def kitty(socket, args, seconds, stdin: nil)
      out, status = run(socket, args, seconds, stdin: stdin)
      [out, status == :ok]
    end

    # [stdout, status] of #kitty's run: status :ok, :failed (no binary, a
    # non-zero exit, an IO error) or :timeout (killed past +seconds+).
    def run(socket, args, seconds, stdin: nil)
      return ["", :failed] if @binary.empty? || !File.executable?(@binary)

      Open3.popen3(@env, @binary, "@", "--to", "unix:#{socket}", *args, unsetenv_others: true, pgroup: true) do |input, stdout, stderr, wait|
        input.write(stdin) if stdin
        input.close
        # A kill past +seconds+ closes the pipes under the readers: quietly.
        # thread-ok: the child's stdout, read and joined in this method
        reader = Thread.new { stdout.read }.tap { |thread| thread.report_on_exception = false }
        # thread-ok: the child's stderr, ended by its EOF or the kill below
        Thread.new { stderr.read }.report_on_exception = false
        unless wait.join(seconds)
          kill(wait.pid)
          return ["", :timeout]
        end
        [reader.value.to_s, wait.value.success? ? :ok : :failed]
      end
    rescue SystemCallError, IOError
      ["", :failed]
    end

    def kill(pid)
      Process.kill("KILL", -pid)
    rescue SystemCallError
      nil
    end
  end
end
