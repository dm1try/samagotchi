# frozen_string_literal: true

require "json"

module Samagotchi
  class Panes
    # panes.rb requires this file before it defines Pane: an autoload, not a
    # circular require, for a load of this file alone.
    autoload :Pane, File.expand_path("../panes", __dir__)

    # kitty's pure parts, ported from the desktop helper's Kitty.swift as
    # they are (socketPath, socketName, the window list) and
    # AgentText.cleanTitle: which files are sockets of a listen_on, and a
    # `kitty @ ls` as panes. Panes runs kitty.
    module Kitty
      module_function

      # listen_on's path with `~`, `$VAR` and `${VAR}` expanded from +env+
      # (an unknown variable stays as written: kitty.conf's `${KITTY_PID}`
      # is not expanded by kitty either). nil for anything but `unix:`.
      def socket_path(listen_on, env)
        text = listen_on.to_s
        return nil unless text.start_with?("unix:")

        path = text.delete_prefix("unix:")
        home = env["HOME"] || Dir.home
        path = home + path[1..] if path == "~" || path.start_with?("~/")
        path.gsub(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/) { |whole| env[Regexp.last_match(1) || Regexp.last_match(2)] || whole }
      end

      # Whether +name+ is a socket name kitty makes from +base+: base
      # itself, base with `-<pid>` appended (listen_on without {kitty_pid}),
      # or base with {kitty_pid} filled in.
      def socket_name?(name, base)
        parts = base.split("{kitty_pid}", -1)
        pattern = parts.map { |part| Regexp.escape(part) }.join("\\d+")
        full = parts.size > 1 ? "\\A#{pattern}\\z" : "\\A#{pattern}(-\\d+)?\\z"
        name.match?(Regexp.new(full))
      end

      # The sockets listen_on names: the files in its folder whose names
      # match, sockets only (a directory listing, never a glob: the path
      # may hold `${ }` literally, which a glob's braces would read as
      # alternation). Sorted.
      def sockets(listen_on, env)
        path = socket_path(listen_on, env) or return []
        dir = File.dirname(path)
        base = File.basename(path)
        Dir.children(dir).select { |name| socket_name?(name, base) }.sort.map { |name| File.join(dir, name) }
           .select { |file| File.socket?(file) }
      rescue SystemCallError
        []
      end

      # A `kitty @ ls` on +socket+ as panes: every window, its key
      # (`<socket>#<window id>`), cleaned title, cwd, the pids of its
      # foreground processes, its user vars, and its tab's layout and
      # focus (the tab's is_focused: the active tab of the focused OS
      # window).
      # @return [Array<Pane>]
      def panes(ls, socket)
        data = JSON.parse(ls.to_s)
        return [] unless data.is_a?(Array)

        data.flat_map do |os_window|
          Array(os_window.is_a?(Hash) ? os_window["tabs"] : nil).flat_map do |tab|
            next [] unless tab.is_a?(Hash)

            Array(tab["windows"]).filter_map { |window| pane(window, socket, tab) }
          end
        end
      rescue JSON::ParserError
        []
      end

      def pane(window, socket, tab = {})
        return nil unless window.is_a?(Hash) && window["id"].is_a?(Integer)

        pids = Array(window["foreground_processes"]).filter_map { |process| process["pid"] if process.is_a?(Hash) && process["pid"].is_a?(Integer) }
        vars = window["user_vars"].is_a?(Hash) ? window["user_vars"].to_h { |name, value| [name.to_s, value.to_s] } : {}
        Pane.new(driver: "kitty", key: "#{socket}##{window["id"]}", title: clean_title(window["title"].to_s),
                 cwd: window["cwd"].to_s, pids: pids, vars: vars, tab_layout: tab["layout"].to_s,
                 tab_focused: tab["is_focused"] == true)
      end

      # The OSC 1337 escape that sets user var +name+ on the window the
      # escape is written to (its value base64, as kitty requires), or,
      # with +value+ nil, unsets it (the no-`=` form; an empty value would
      # leave the var set to "").
      def user_var(name, value)
        record = value.nil? ? name.to_s : "#{name}=#{[value.to_s].pack("m0")}"
        "\e]1337;SetUserVar=#{record}\a"
      end

      # A title without the status glyph agents put in front ("✳ Claude Code").
      def clean_title(title)
        first = title[0]
        return title unless first && first.ord > 127 && !first.match?(/\p{Alpha}/) && title[1] == " "

        title[2..]
      end

      # The socket #open launches on, of +lists+ ([socket, its `ls`] for
      # each kitty that answered): the one with a focused OS window, else
      # the newest socket file (the kitty started last); nil for none.
      def target(lists)
        focused = lists.find { |_, ls| focused?(ls) }
        return focused.first if focused

        lists.map(&:first).max_by { |socket| File.mtime(socket) }
      rescue SystemCallError
        lists.map(&:first).last
      end

      # Whether a `kitty @ ls` has an OS window with the focus.
      def focused?(ls)
        data = JSON.parse(ls.to_s)
        data.is_a?(Array) && data.any? { |os_window| os_window.is_a?(Hash) && os_window["is_focused"] == true }
      rescue JSON::ParserError
        false
      end

      # +text+ as one bracketed paste, its own paste markers taken out (as
      # the helper's AgentText.text).
      def bracketed(text)
        "\e[200~#{text.to_s.gsub("\e[200~", "").gsub("\e[201~", "")}\e[201~"
      end

      # A `<socket>#<window id>` key back into [socket, id]; nil for another.
      def parse(key)
        socket, id = key.to_s.rpartition("#").values_at(0, 2)
        number = Integer(id, 10, exception: false)
        socket.empty? || number.nil? ? nil : [socket, number]
      end
    end
  end
end
