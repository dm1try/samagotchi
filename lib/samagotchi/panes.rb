# frozen_string_literal: true

require "open3"
require_relative "config"
require_relative "panes/kitty"

module Samagotchi
  # Panes: where an agent's own UI runs (a kitty window) and where the human
  # can walk in. A pane carries no peer message. Read-only here: #list,
  # #find a pid's window, #show it (focus-window, which moves the user's
  # screen: Plugin::Peer runs it only under the user-typed seam). One
  # driver, kitty, through `kitty @ --to unix:<socket>`, with kitty's own
  # KITTY_* variables taken out of its env (as the desktop helper's
  # KittyRunner#kittyEnv does: a worker started from a kitty window must
  # not talk to that one, nor fill in the ${KITTY_PID} kitty keeps
  # literal). kitty.listen_on and kitty.binary are read when used
  # (Config.get is live). No kitty (listen_on unset, not running, the pid
  # in no window): nothing found, no error. See docs/internals/panes.md.
  class Panes
    # A window: its +driver+ ("kitty"), +key+ (`<socket>#<window id>`),
    # +title+ (cleaned), +cwd+ and the +pids+ of its foreground processes.
    Pane = Data.define(:driver, :key, :title, :cwd, :pids)

    LS_SECONDS = 2
    SHOW_SECONDS = 5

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

    # Brings +pane+'s window to the front (its tab, its OS window).
    # @return [Boolean] whether kitty did (false: the window is gone)
    def show(pane)
      socket, id = Kitty.parse(pane&.key)
      return false unless socket && pane.driver == "kitty"

      _, ok = kitty(socket, ["focus-window", "--match", "id:#{id}"], SHOW_SECONDS)
      ok
    end

    private

    # [stdout, success] of `kitty @ --to unix:<socket> <args>`, killed past
    # +seconds+.
    def kitty(socket, args, seconds)
      return ["", false] if @binary.empty? || !File.executable?(@binary)

      Open3.popen3(@env, @binary, "@", "--to", "unix:#{socket}", *args, unsetenv_others: true, pgroup: true) do |stdin, stdout, stderr, wait|
        stdin.close
        reader = Thread.new { stdout.read }
        Thread.new { stderr.read }
        unless wait.join(seconds)
          kill(wait.pid)
          return ["", false]
        end
        [reader.value.to_s, wait.value.success?]
      end
    rescue SystemCallError, IOError
      ["", false]
    end

    def kill(pid)
      Process.kill("KILL", -pid)
    rescue SystemCallError
      nil
    end
  end
end
