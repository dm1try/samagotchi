# Panes: the windows agents run in

A pane is where an agent's own UI runs and where the human can walk in: today a kitty window. It carries no peer
message (that is the mailbox, [peers.md](peers.md)). `list`, `find`, `find_var` and `show` find and raise a window;
`open`, `alive?` and `paste` open a window (a background tab, or one next to the session's chi terminal) and type
into it (claude-peer's and codex-peer's `/<peer> start`, `Plugin::PeerStart`).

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
- **What `ls` gives a `Pane`:** besides the key, title, cwd and pids, the window's `user_vars` (`vars`) and its tab's
  `layout` (`tab_layout`: `fat`, `splits`, `stack`…; "" when `ls` has none) and `is_focused` (`tab_focused`: the
  active tab of the focused OS window). kitty 0.49.2's `ls` has all of them (`Window.as_dict`, `TabManager.list_tabs`).
- **The session's terminal (the mark):** the attached TUI (`TerminalUI::AttachLauncher#mark_window`) sets the user var
  `chi_session` (`Panes::SESSION_VAR`) on its own window to `<session id>:<its pid>` (`Panes.session_mark`) with the
  OSC 1337 `SetUserVar` escape (`Kitty.user_var`: the value base64, as kitty requires), written before the live
  region opens and unset (the no-`=` form; an empty value would leave `""`) after it closes, in `run`'s outer
  `ensure`, so every way out but kill -9 clears it. Only with `KITTY_WINDOW_ID` set and stdout a tty (a piped
  `chi -p … | tee` never gets it), never for a `--remote` attach. No socket is needed (an escape, not
  `kitty @ set-user-vars`). Inside tmux the escape is dropped unless tmux passes it through: no mark, so a start
  opens a tab. `spec_helper` drops `KITTY_WINDOW_ID`, so a suite run in kitty marks nothing.
- **Finding the mark:** `find_var(name, id)` is the window whose var `name` matches `\A<id>:(\d+)\z` (the id
  escaped) while that pid is among its foreground pids: a TUI killed hard leaves its mark on a window that may run a
  shell now, and that one never matches. Several (two attached terminals of one session): the focused tab's first,
  else the first in `ls` order. on its socket: it brings a background tab forward, and a background OS
  window (checked with `kitty @ ls`'s `is_focused` while the screen was unlocked).
- **Open:** `open(command:, cwd:, title:)` runs `launch --type=tab --keep-focus --cwd DIR --tab-title TITLE ARGV…`
  on the kitty whose OS window is focused (`ls`'s `is_focused`), else the live socket file with the newest mtime (the
  kitty started last), and returns `PaneRef(driver, key)`, the key `<socket>#<window id>` from the id `launch`
  prints. A tab only: `--type=os-window --keep-focus` doesn't keep the focus (the step-0 spike). `launch` has its own
  15 s limit (`LAUNCH_SECONDS`; `ls` 2 s, the rest 5 s): one killed early may still open a tab no ref names. No socket answering
  raises `Panes::Unavailable`, the one message "kitty isn't running or `kitty.listen_on` isn't set"; a launch that
  fails or prints no id raises `Panes::Error`.
- **Open next to a window:** `open(…, next_to: pane)` runs, on **that pane's own socket** (checked as any ref is),
  `launch --type=window --match window_id:N --next-to id:N --location=LOC --keep-focus --cwd DIR ARGV…`. The
  `--match window_id:N` picks the pane's tab: over remote control kitty ignores `--next-to` unless the matched window
  is in the target tab, the active one by default, so without it the window would land in whatever tab the user is
  in (`window_id:`, not `id:`, which for `launch` first looks for a tab id). `LOC` is `split` in the `splits` layout,
  else `neighbor` (the slot after it: in `fat`, the default layout, a strip under chi). No `--title` (it would freeze
  the title the command sets, which Show's lists read). A non-zero exit (the window gone since the `ls`, a kitty that
  refuses `--next-to`, anything: stderr isn't read) raises `Panes::SplitFailed`; a timeout raises `Panes::Error`,
  never `SplitFailed`, since a slow launch may still open its window (`run` tells `:timeout` from `:failed`).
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

`ctx.panes` (`Plugin::Panes`, [plugins.md](../plugins.md)) is the plugin's view, built with its session's id:
`find(pid:)`, `alive?(ref)`, and `show`, `open` and `paste`, which raise `Plugin::Panes::NotTyped` unless the command was typed or tapped by a person
(`ctx.user_typed?`, `UserTyped`): they act as the user on their screen, so no tool call, `chi send`, agent, participant, schedule, delegate or plugin path reaches them. The seam trusts the request's client id, so it is an accident guard as the guardrails are ([guardrails.md](../guardrails.md#protected-paths)), not a sandbox: a model's shell holding the Bridge's secret could still post as a UI, as it can a `!` line. Nothing derived from `.here` is used to open or
paste: `/<peer> start` keeps its `PaneRef` in the bundle's own session state (`state.json` under `ctx.session_dir`, a
`SessionStores` row removed with the session), never in the mailbox. That file is not protected (chi's own tools can
write it), so a ref is checked on every use instead: `alive?`, `show` and `paste` take a ref only when its socket is
one of `kitty.listen_on`'s own (`Kitty.sockets`), else they answer as for a closed tab and run no `kitty @`; a paired
session's `/<peer> show` also needs the paired peer's pid in that window. A continue doesn't carry that state (the
pairing it does).

`Plugin::Panes#open(command:, cwd:, title:, in: :tab)` (another `in:`, a string too, is an `ArgumentError`): `:tab` is the background tab; `:pane` is `find_var` of this
session's mark, then a window next to it, else a tab: no mark, the mark's tab in the `stack` layout (the window
would open hidden behind chi, `--keep-focus`), or a `SplitFailed` (one tab launch then; a timeout gets none and
raises as any open error). A block gets a `Plugin::Panes::Placed(kind, why)`: `:pane`, or `:tab` with the reason
(`NO_TERMINAL`, `STACKED`, `SPLIT_FAILED`) when a pane was asked for. Either way it returns the `PaneRef`, so
`alive?`, `show`, `paste` and the saved record work the same for a pane and a tab (all per window). A start tapped
in chi web or on the phone opens next to the session's attached TUI too when there is one: the rule names the
session's terminal, not where the tap came from. One extra `ls` per start (`find_var`; the tab path has its own).

`/<peer> start` (`Plugin::PeerStart`): the checks (typed, no live pairing, claude-peer's start hook current), then
the wait (`ctx.peers.wait`), then `open` with `[$SHELL, -l, -c, "exec <start_command>"]` (the account's shell when
`$SHELL` is unset) and `in:` from the bundle setting `open_in` (`pane`, the default, or `tab`; another value means
`pane`, and the start line names it: no setting checks values, only keys and types). The start line says what
opened ("opened a pane next to this chi", or "opened a background tab "<title>" (why)"); every later line says
"kitty window" for both, so the saved record needs no kind. An open wait (`/<peer> pair`'s) is kept, not rewritten; a pane error takes back only the wait
this start wrote (`ctx.peers.stop_waiting(name, mark)`, `PeerPresence.drop_wait`: never another wait nor an announce's
claimed file), so a refusal leaves no mark of its own. A second start while the wait is open and its window `alive?` (a
double tap) is refused, "already starting claude · chi <id8> in kitty …" (chi's label, the saved `title`: a
pane carries no title of chi's); two at the same moment take turns on a flock
(`start.lock` in `ctx.session_dir`, held across the checks, the wait and the open: commands run in parallel). The window
is checked once more 1.5 s after the launch (`PeerStart.settle_seconds`): gone already (its command not found), the
start's wait is taken back and the reply names `start_command`. The
status card's started row (scene 5) shows while the ref is `alive?` and the paired Claude's pid (its `PeerHere`) runs
in that window, and "its kitty window is closed" once the ref is gone and so is the pairing's socket.

Specs: `spec/panes_spec.rb` (on `spec/fixtures/desktop/fake_kitty`, which answers `ls`, `launch`, `focus-window`,
`send-text` and `send-key`, and logs the argv, stdin and `KITTY_*` env it got; its canned windows carry pids and
`user_vars`, its tabs `layout` and `is_focused`, its OS windows `is_focused`; `launch --match window_id:N` adds the
window to N's tab or exits 1, and `$FAKE_KITTY_SPLIT_FAILS` / `$FAKE_KITTY_LAUNCH_SLEEP` play a kitty that refuses
`--next-to` and a slow launch), `spec/terminal_ui/attach_launcher_spec.rb` (the mark),
`spec/samagotchi/plugin/panes_spec.rb` (what `ctx.panes` refuses) and
`lib/samagotchi/bundles/claude-peer/spec/start_spec.rb` (`/claude start`, `/codex start`). No spec reaches a running kitty
([testing.md](../testing.md)).
