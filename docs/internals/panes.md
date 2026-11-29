# Panes: the windows agents run in

A pane is where an agent's own UI runs and where the human can walk in: today a kitty window. It carries no peer
message (that is the mailbox, [peers.md](peers.md)). `list`, `find` and `show` find and raise a window; `open`,
`alive?` and `paste` open a background tab and type into it (claude-peer's and codex-peer's `/<peer> start`,
`Plugin::PeerStart`).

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
- **Open:** `open(command:, cwd:, title:)` runs `launch --type=tab --keep-focus --cwd DIR --tab-title TITLE ARGV…`
  on the kitty whose OS window is focused (`ls`'s `is_focused`), else the live socket file with the newest mtime (the
  kitty started last), and returns `PaneRef(driver, key)`, the key `<socket>#<window id>` from the id `launch`
  prints. A tab only: `--type=os-window --keep-focus` doesn't keep the focus (the step-0 spike). `launch` has its own
  15 s limit (`LAUNCH_SECONDS`; `ls` 2 s, the rest 5 s): one killed early may still open a tab no ref names. No socket answering
  raises `Panes::Unavailable`, the one message "kitty isn't running or `kitty.listen_on` isn't set"; a launch that
  fails or prints no id raises `Panes::Error`.
- **Alive and paste:** `alive?(ref)` is `ls --match id:N` on the ref's socket. `paste(ref, text, enter:)` is the
  helper's `KittyRunner#send`: `alive?` first (send-text reports nothing for a gone window), then
  `send-text --match id:N --bracketed-paste=disable --stdin` with the text wrapped in `ESC[200~ … ESC[201~` (its own
  markers taken out, as `AgentText.text`), then `send-key --match id:N enter` when `enter`. No in-tree caller pastes
  yet: `/codex start` passes its first prompt as Codex's own argument (`codex [PROMPT]`), which doesn't race the
  TUI's start as a paste would.
- **Config:** `kitty.listen_on` and `kitty.binary` are read at each call (`Panes.from_config`, `Config.get`); their
  lifecycle is `next_pane_lookup` (the desktop helper still copies them into its launch file).
- **No kitty** (unset, not running, the pid in no window, the binary missing): nothing found, no error; a row then
  has no Show.

`ctx.panes` (`Plugin::Panes`, [plugins.md](../plugins.md)) is the plugin's view: `find(pid:)`, `alive?(ref)`, and
`show`, `open` and `paste`, which raise `Plugin::Panes::NotTyped` unless the command was typed or tapped by a person
(`ctx.user_typed?`, `UserTyped`): they act as the user on their screen, so no tool call, `chi send`, agent, participant, schedule, delegate or plugin path reaches them. The seam trusts the request's client id, so it is an accident guard as the guardrails are ([guardrails.md](../guardrails.md#protected-paths)), not a sandbox: a model's shell holding the Bridge's secret could still post as a UI, as it can a `!` line. Nothing derived from `.here` is used to open or
paste: `/<peer> start` keeps its `PaneRef` in the bundle's own session state (`state.json` under `ctx.session_dir`, a
`SessionStores` row removed with the session), never in the mailbox. That file is not protected (chi's own tools can
write it), so a ref is checked on every use instead: `alive?`, `show` and `paste` take a ref only when its socket is
one of `kitty.listen_on`'s own (`Kitty.sockets`), else they answer as for a closed tab and run no `kitty @`; a paired
session's `/<peer> show` also needs the paired peer's pid in that window. A continue doesn't carry that state (the
pairing it does).

`/<peer> start` (`Plugin::PeerStart`): the checks (typed, no live pairing, claude-peer's start hook current), then
the wait (`ctx.peers.wait`), then `open` with `[$SHELL, -l, -c, "exec <start_command>"]` (the account's shell when
`$SHELL` is unset). An open wait (`/<peer> pair`'s) is kept, not rewritten; a pane error takes back only the wait
this start wrote (`ctx.peers.stop_waiting(name, mark)`, `PeerPresence.drop_wait`: never another wait nor an announce's
claimed file), so a refusal leaves no mark of its own. A second start while the wait is open and its tab `alive?` (a
double tap) is refused, "already starting in kitty tab …"; two at the same moment take turns on a flock
(`start.lock` in `ctx.session_dir`, held across the checks, the wait and the open: commands run in parallel). The tab
is checked once more 1.5 s after the launch (`PeerStart.settle_seconds`): gone already (its command not found), the
start's wait is taken back and the reply names `start_command`. The
status card's started row (scene 5) shows while the ref is `alive?` and the paired Claude's pid (its `PeerHere`) runs
in that window, and "its kitty tab is closed" once the ref is gone and so is the pairing's socket.

Specs: `spec/panes_spec.rb` (on `spec/fixtures/desktop/fake_kitty`, which answers `ls`, `launch`, `focus-window`,
`send-text` and `send-key`, and logs the argv, stdin and `KITTY_*` env it got; its canned windows carry pids, its OS
windows `is_focused`) and `spec/samagotchi/bundles/claude_peer_start_spec.rb`. No spec reaches a running kitty
([testing.md](../testing.md)).
