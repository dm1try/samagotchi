# Panes: the windows agents run in (read-only)

A pane is where an agent's own UI runs and where the human can walk in: today a kitty window. It carries no peer
message (that is the mailbox, [peers.md](peers.md)). Build 1 of the peer handshake has `list`, `find` and `show`
only; opening a tab and pasting into it are later.

`Samagotchi::Panes` (`lib/samagotchi/panes.rb`), the pure parts in `Panes::Kitty` (`panes/kitty.rb`), ported from the
desktop helper's `Kitty.swift` as they are:

- **The sockets:** `kitty.listen_on`'s `unix:` path with `~`, `$VAR` and `${VAR}` expanded from the env, an unknown
  one kept literal (kitty.conf's `${KITTY_PID}` is a literal file name); the files of its folder named the base,
  the base `-<digits>`, or the base with `{kitty_pid}` filled, sockets only. A plain directory listing, never a glob
  (its braces would read `${KITTY_PID}` as alternation). A lookup asks every socket.
- **The env:** kitty runs with `KITTY_*` removed (as the helper's `KittyRunner#kittyEnv`), so a worker started from a
  kitty window never talks to that one by its variables. The literal socket name and the absolute `kitty.binary`
  work from a process with no `KITTY_*` (the spike checked it from a stripped env).
- **Finding a window:** the one whose `foreground_processes[].pid` contains the pid (membership: never
  `windows[].pid`, which is the login wrapper or a launcher's sh). Its title is `windows[].title` (never the tab's:
  a tab holds several windows), cleaned as the helper's `AgentText.cleanTitle` (the status glyph dropped).
- **Show:** `focus-window --match id:N` on its socket: it brings a background tab forward, and a background OS
  window (checked with `kitty @ ls`'s `is_focused` while the screen was unlocked).
- **Config:** `kitty.listen_on` and `kitty.binary` are read at each call (`Panes.from_config`, `Config.get`); their
  lifecycle is `next_pane_lookup` (the desktop helper still copies them into its launch file).
- **No kitty** (unset, not running, the pid in no window, the binary missing): nothing found, no error; a row then
  has no Show.

`ctx.panes` (`Plugin::Panes`, [plugins.md](../plugins.md)) is the plugin's view: `find(pid:)` and `show(pane)`,
which raises unless the command was typed or tapped by a person (`ctx.user_typed?`, `UserTyped`): Show moves the
user's screen. Nothing derived from `.here` is used to open or paste.

Specs: `spec/panes_spec.rb` (on `spec/fixtures/desktop/fake_kitty`, which answers `ls` and `focus-window` and logs
the `KITTY_*` env it got; its canned windows carry pids).
