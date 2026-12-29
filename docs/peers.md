# Peers: another agent beside chi

A **peer** is another agent's session the user works with beside chi: a Claude Code session (the claude-peer
bundle), a Codex CLI session (codex-peer), or Mistral's Vibe CLI (vibe-peer). chi sends it a part of its work (`claude_send`, `/claude validate`),
and the peer answers into chi. Each answer is a **message** in the session's **mailbox**: its own note in the
conversation, in order, with its text. chi says what it did with each one, on the peer's terminal and in the
peer chip. How it is built: [internals/peers.md](internals/peers.md).

## Vibe

Install `chi bundle install vibe-peer`, then open `/vibe install-skill` in chi and review and install the Vibe plugin.
The card shows the two `[tools.bash]` allowlist entries to add to Vibe's `config.toml` (without them Vibe asks before
each chi command); chi never edits it. Quit Vibe and run `vibe --resume <id>` after installing: an open Vibe does not
load the new hooks, even with `/reload-plugins`.
The status and install cards warn if chi's launcher is missing or not executable; start a chi session worker or
run `chi sessions restart <id>` to recreate it.
Say "pair with chi" in Vibe; `/vibe pair` can first make chi wait. Vibe's `/clear` changes its session id, so pair again.

`vibe_send` and `/vibe validate` or `/vibe context` put messages in chi's outbox. They **wait**: Vibe's hook hands
them over with your next message there, or, for a validate or question, when its running turn ends. Context waits for
your next message. Nothing wakes an idle Vibe. `/vibe` shows the Vibe session and whether each message is waiting,
offered or handed over; `/vibe unpair` clears the outbox. A user's own `post_agent` deny hook can delay chi's question
until the next turn. After a turn-end hand-over, a ✓ line under Vibe's answer names what chi sent (the ⚠ line can be
folded into Vibe's command group). In chi web, the peer popover counts messages not handed over yet separately from
the last-sent time, which only names a message the hook handed over. A start-of-turn offer is at-most-once: if Vibe's
hook dies before Vibe reads it, the message is lost. A turn-end offer is retried. Continuing chi while Vibe is
mid-turn may carry an offered message back as waiting and hand it over twice; its `ref:` identifies it.

## Pairing

There are two ways in, and neither needs a session id copied by hand:

- **In chi: `/claude pair`.** With exactly one Claude Code session open in this project it pairs at once. With
  none, the session waits 10 minutes: the next Claude you start in the project pairs on its own, and its start
  context says `paired with chi 3f2a9c1e (<title>)`. With several, the session waits and a card lists them, a row
  each (its kitty window's title, folder and age) with **Show** (brings that window to the front) and **Pair**.
  `/claude` alone shows the same list, or that none is open, or the wait. `/claude unpair` (or the chip's Unpair,
  or the waiting chip's Cancel) ends the pairing or the wait. When a wait runs out, one line says so: "No Claude
  Code session came in 10 min; /claude pair to wait again." On a session already paired, `/claude pair` refuses
  ("unpair first"), unless that Claude is gone (its inbox socket missing): then the pairing ends, the reply says so,
  and it pairs or waits as above. `/codex pair` only waits: Codex doesn't list itself, and its pairing is never gone.
- **A Claude of another project.** When Claude Code sessions are open in other projects, the same cards list them
  too, under **In other projects**, after this project's (at most 8 rows in all; the rest is counted), each with
  **Show** and **Pair** (`/claude pair <id8>`). One of those pairs only when you tap it or type it: an agent's `chi
  send "/claude pair …"` is refused, and everything that pairs by itself (one Claude here, the 10-minute wait, "pair
  with chi" with no id, the start hook) stays in the project. One Claude may be paired with several chi sessions, in
  one project or more; a new pairing ends none of the others. A Claude that is paired already takes no waiting session
  by itself when it starts again. Worktrees of one repository are one project. When the two work in different
  projects, chi's note says "Paired with a Claude Code session in another project (folder F): give full paths.", and
  each message chi sends has a `folder:` line with chi's folder under its `ref:` line (Claude's chi-peer skill says
  what it means: `/claude install-skill`, Replace, for an older copy). A Claude without the start hook isn't listed, so
  it gets neither.
- **In the peer: "pair with chi".** Its `chi-peer` skill (`/claude install-skill` or `/codex install-skill`
  installs it) runs its pair script with no id, `chi peer pair claude --here …`: it pairs with the session that
  waits in this project, else the chi session of this project that runs now and is paired with this peer already
  (it says paired: codex-peer's start hook paired it), else the one chi session of this project that runs now, else
  it lists them and the peer asks you which. A session paired with another Claude already is refused ("/claude unpair there first"), never
  replaced, unless that Claude is gone (its inbox socket missing): then the pairing ends, as `/claude pair` ends it,
  and it says so; one another pairing is taking right now is refused too ("try again"). With an id it pairs that session
  (replacing its pairing):

```sh
chi peer pair claude <session id> --address <where chi sends> --from "<who paired>" [--peer-session <its id>]
```

- `--address` is where chi's sends go: Claude Code's inbox socket, Codex's thread id. A pairing without one
  answers only: the peer can say, chi can't send to it (a peer on another machine with no forwarded socket).
- Pairing again with an id replaces the pairing whole: its address, who paired (`--from`) and its peer session
  (dropped when not passed). `--peer-session` names the peer's own session (Claude's pair script
  passes `CLAUDE_CODE_SESSION_ID`): it is how a restart finds its pairing.

**Claude's start hook.** A Claude Code session lists itself here only with claude-peer's start hook: the
`/claude install-skill` card's **Add the start hook…** shows the exact line and the merged settings as a diff,
and that card's **Add the start hook** merges it into Claude Code's settings.json, on your tap only. It runs `chi peer announce claude` when an interactive Claude starts (never a
headless `claude -p`; subagents start no session). With it a Claude restart (`claude --resume`) keeps its pairing
(its start context says `chi <id8>: pairing refreshed`), and a `/clear` keeps it too. Without it, `/claude pair`
finds no Claude, and the peer pairs again with "pair with chi" after a restart. The line names the chi of your chi
home (`ChiShim.path`): run without one (a checkout's `bin/chi`, a state with no chi home) it can point at a chi that
isn't there, and its `2>/dev/null || true` (a failing hook would show "hook failed" in Claude) hides that; the status
card says when the line points at a chi that is gone.

**Codex's start hook.** codex-peer has one too: the `/codex install-skill` card's **Add the start hook…** shows the
exact line (`<chi> peer announce codex 2>/dev/null || true`) and the merged `$CODEX_HOME/hooks.json` (else
`~/.codex/hooks.json`) as a diff, and its card's **Add the start hook** appends it there on your tap: the one file it
writes, never `config.toml`, every other hook kept in its place (Codex keys a hook's trust by its place). With it, a
new Codex in this project pairs with a session that waits (`/codex pair`, `/codex start`) at its **first message**,
whatever it says ("look at the failing spec"), so no turn goes to "pair with chi"; its start context says `paired with
chi <id8> (<title>): …`. Codex fires the hook with the first message, never while it sits idle, so a Codex already open
still pairs with "pair with chi". A `codex exec` (a Codex builder, a review run), an `exec resume` and a `codex resume`
never take the wait: chi reads the first line of the session's rollout file and pairs only a fresh interactive Codex
(checked on Codex 0.172.0). A Codex subagent should not take it either (untested: the check fails closed unless its
`thread_source` and `originator` match an interactive Codex's). A `/new` in a Codex window starts a new thread, which
likely takes the wait, as a new window does. There is no list of Codex sessions in `/codex pair` (a Codex can't be told alive, nor
shown).
- **Review it in Codex.** Codex asks you to review a new or changed hook the next time it starts ("Hooks need
  review": choose Review hooks, or `/hooks` later, and trust it); until then it skips the hook, silently. chi never
  writes Codex's trust and never passes a trust-bypass flag. A Codex started by `/codex start` stops on that screen
  in its kitty window the first time: its opened line says so; Show the window and answer it.
- A line pointing at a chi that is gone (a moved chi home) shows on the status card; adding it again changes the hook,
  so Codex asks for the review again.
- Codex runs an interactive session's hooks in its app-server daemon, with the env of the Codex that started the
  daemon: a `CHI_REMOTE` there makes chi exit before the announce, and `2>/dev/null || true` hides it (nothing pairs,
  nothing shows). The card reads only `$CODEX_HOME/hooks.json`: an announce line you put in `config.toml`'s `[hooks]`
  or a project's `.codex/hooks.json` isn't seen (the card offers to add it).

**Start one in kitty: `/claude start`.** chi makes the session wait, then opens a kitty window in the session's
folder, running `claude` through your login shell (the setting `bundles: claude-peer: start_command:` replaces it, a
shell line, so you can add flags; read when the session's worker starts, as every bundle setting is, so restart the
session after changing it); the Claude there pairs on its own when it starts, through the start hook. Where it opens:

- **A pane next to this chi** (the default): when this session's chi terminal runs in kitty, Claude opens in that
  terminal's tab, beside it, whichever tab you are in now: a split in kitty's `splits` layout, the layout's next slot
  in the others (in `fat`, kitty's default, a strip under chi). The start line says "opened a pane next to this chi".
  The same from chi web or the phone, while the session's terminal is attached.
- **A background tab** titled `claude · chi <id8>` otherwise, and the start line says why: no chi terminal of this
  session in kitty (a start from chi web with no terminal attached, a chi terminal in another app or inside tmux), its
  tab in the `stack` layout (the pane would hide behind chi), or kitty refusing the pane. The tab opens in the kitty
  whose window has the focus, else the one started last. `bundles: claude-peer: open_in: tab` always opens the tab
  (`open_in: pane` is the default; another value is taken as `pane`, and the start line says so).

Neither takes the focus. With two chi terminals of the session in kitty, the one in the focused tab wins. `/claude`
then says **Paired · started by chi** with chi's label for it, `claude · chi <id8>` (a pane carries no title of
chi's; only the tab is titled so), and **Show** (`/claude show`, which brings the window to
the front); once the window is closed it says so, with **Start one in kitty**. It needs kitty with remote control (`kitty.listen_on`, [configuration.md](configuration.md#desktop-helper-agents-in-kitty-and-tmux)):
without it, "kitty isn't running or `kitty.listen_on` isn't set", and nothing waits. It refuses on a session already
paired, and without the start hook ("install the start hook first"). From the phone it works the same while kitty runs
on the working machine. `/codex start` opens Codex the same way (`bundles: codex-peer: start_command:`, default
`codex`, and `open_in`) with the first prompt "pair with chi", which runs the skill's pair and so spends one Codex turn; it needs no
hook (with Codex's start hook, the hook pairs at that first message and the skill's pair says paired). Start, Show and pasting into a window run only from your typing or tap: no tool call, `chi send`, agent, participant,
schedule or delegate reaches them. A second Start while the first window is still starting is refused, two at the same
moment included (they take turns). A window that closes at once (its command isn't found in the login shell's PATH: it
runs as `$SHELL -l -c "exec <start_command>"`) is said so, and leaves no wait; after its Claude ended, the status card's
title reads `claude-peer: ended` and the chip `Claude · ended`.

Who is here is a folder any local process can write (it sits in the mailbox root): a row shows nothing a forger
can't set, and your Pair is what trusts it, as the pair and say commands are unauthenticated already.
- `chi peer unpair claude <id>` ends the pairing. Its messages stay, and chi still reads those it hasn't. The
  peer chip's **Unpair** does the same.
- `chi peer pair` refuses a session whose live worker is older than the mailbox ("restart the session"). Pairing a
  session that was continued pairs its chain's live link and names it (`3f2a9c1e  paired with Claude (session
  1a2b3c4d continued as 3f2a9c1e)`); `unpair` of one ends the old link's pairing and the live link's, and `ls` lists
  the live link's peers, naming it.
- A pairing that starts or ends adds one non-waking note to the conversation (absorbed between turns; no system prompt
  change, no tool change): "Paired with a Claude Code session (folder F). claude_send reaches it; its answers arrive
  as notes." (Codex: "a Codex session", codex_send; the folder only when known), or "No longer paired with Claude Code
  (unpaired)." or "(its inbox is gone)." A socket refresh (the same peer session paired again) adds none.

Which agents are peers is the bundles' to say (`chi.peer NAME` in plugin code), never a file's. A message from
a name no loaded bundle declared is refused with "no bundle in that session declares peer NAME".

Reloading a peer bundle swaps its declared names too. A dropped name's pairing stays, but messages from that name
are refused as undeclared until a version declares it again. Waiting mail is read on the next worker mail pass after
the name returns, without needing another message.

A peer bundle that is out of a session ([Bundles on demand](configuration.md#bundles-on-demand)) declares no name
there, so a message to that session is refused in the same words until `/bundle claude-peer` loads it.

## Saying something: `chi peer say`

```sh
chi peer say claude <id> --wake --re s-ab12cd --summary "validate step 2: VERDICT CHANGES, 2 issues" --wait 8 < answer.md
```

The skills write the answer to a file first (`$TMPDIR/chi-peer/answer-<ref>.md`) and say it from there, so a say
refused with "try again in a moment" is run again as it is, without writing the answer twice. They never run it
again after a `#N received` line or a failure with no line: nothing stops a second write of the same message.

- `--wake` or `--nowake` is required: `--wake` asks chi to run a turn for it (a validate's answer, a question's,
  a message chi should act on now); `--nowake` leaves it as a note for chi's next turn.
- `--re` names the send it answers (the `ref:` line of chi's message); leave it out for a message the peer starts.
- `--summary` is one line (200 characters); the text is stdin, or `-m TEXT`, up to 1 MiB.
- `--wait SECONDS` (0 to 30) waits for chi's answer; the skills use 8.

It prints one line, which the skills tell the agent to quote to its user:

| What chi did | The line |
|---|---|
| started a turn | `#12 received · woke chi` |
| held it | `#12 received · held: 3 peer turns in a row (peer.turns) · waits for the user's next message`, `held: chi's cache is cold · waits for the user's next message` |
| took it as background | `#12 received · noted` |
| can't say yet | `#12 received · chi is in a turn: it reads this when the turn ends`, `chi is stopped: it reads this when its user starts it (chi --resume 1a2b3c4d)` (a peer's say never starts a stopped session), `this session is archived: …`, `chi's worker isn't running and couldn't be started from here: …` |
| nothing within the wait | `#12 received · no answer from chi yet` |
| refused | `refused: no bundle in that session declares peer claude` (exit 1) |

Other messages of the same peer held and unread follow: `· also held: #10, #11 (paused)`. A say to a session that was
continued goes to its chain's live link (below), and its line ends `· session continued as 3f2a9c1e: answer there`. A held message is not
lost: it is a note, and the user's next message lets chi read it. The skills say not to send it again, and not to
`chi send` past it.

A say is refused, with nothing written, for: no such session; a session being deleted; a continued one whose live
link isn't paired (a chain an older chi continued: `this session was continued as <id>: say it there`, naming that
link); one being continued right now (`this session is being continued as
<id>: say it again in a moment`: its new link saved or not); one busy with another change (`this session is busy
with another change; try again in a moment`); not paired (`not paired: run the pair script`); an older worker
(`restart the session`); 200 messages chi hasn't read yet.

Through `--remote NAME` (or `CHI_REMOTE`) the remote's chi web does the say and the wait, and returns the line.

## What chi does with a message: the receipts

The worker takes the peer's messages in order, between turns, and writes one receipt per message:

- `woke` (a turn started for it), `held` with a reason, `noted` (it asked for no turn), `refused`;
- then `read` once a turn starts with it in the conversation, and `completed`, `failed` or `stopped` when that
  turn ends.

Held reasons: `off` (`peer.turns` is 0), `cold` (chi's cache is cold: below), `paused` (after a failed wake turn),
`continue` (a continue offer waits), `max_wakes`, `peer turns`, `queued`, `exit`, `leaving`, `before a turn`.

`chi peer ls <id>` lists each peer, its pairing and its newest messages with their receipts; the peer chip's list
shows the same words (`held · peer turns`, `read`, `completed`).

## The budget: `peer.turns`

A peer's messages may wake chi `peer.turns` times in a row (default 3) with nothing typed by the user, within
`session.max_wakes`. Past it they wait as notes, the say's line says so, and the TUI and the web say it once. A
message whose summary ends its round with `VERDICT OK` wakes chi once more to close it, held only by
`session.max_wakes`. Only input typed in the web or a TUI resets the count: `chi send` does not, since a peer can
run it. The count outlives the worker (an idle exit, a restart), so a peer that speaks every 40 minutes is held after
`peer.turns` wakes as one that speaks every minute is. `peer.turns: 0` means a peer's message never wakes chi.
`context.wake` is attached context's only.

## A cold cache

A turn on a cold prompt cache reads the whole conversation again at the write price, where a warm one pays a tenth of
it. So a message the peer starts on its own (no `--re` naming one of chi's sends) and a `VERDICT OK` closer don't wake
chi while its cache is cold: they wait as notes for the user's next message (`held: chi's cache is cold`, the chip's
`held · cold`, and the TUI and the web say it once). "Cold" is all of:

- chi's model is a Claude model on a remote host, whose requests carry cache breakpoints, so the host keeps a cache
  with a TTL (through an OpenAI-style host such as OpenRouter, or a remote `api: anthropic` host whose dialect sends
  them); a local model has no remote TTL and is never held, whatever its API;
- the last turn ended longer ago than `cache.ttl` (5 minutes, or an hour with `1h`);
- the conversation is over 20,000 tokens (the size the last turn saved); a smaller one is cheap to read again.

An answer chi asked for (its `--re` names a send chi made to that peer, in this session or the one it continues,
that no earlier message answered) wakes chi cold or warm, and so does a batch holding one. Anything chi can't tell (no turn yet, no saved size) counts
as warm.

## Quiet pairings

When chi's model sends to a peer it hasn't exchanged anything with for `peer.quiet_minutes` (30 by default; 0 turns
this off), the peer's own session may have gone cold too, so you decide. "Exchanged" is the pairing, a send to it, or
a message from it, also in the session this one continues. Then:

- in a turn you started from the web or a TUI, you get a question: "Claude last heard from chi 2 h ago: still
  paired, but its session may be cold. Send?" (Send / Don't send; a parent agent can't answer Send). Don't send holds
  for the rest of that turn, so the model trying again doesn't ask again;
- in any other turn (a schedule's, a delegate's, a wake turn, `chi send`'s) nobody is there to answer: the send is
  refused at once and the model is told you decide;
- a `/claude …` or `/codex …` you type never asks.

The pairing stays: there is no need to pair again. `/claude` (or `/codex`) shows `quiet 2 h, still paired: a send
from the model asks first`. If chi sees that the Claude session is gone (its inbox socket is missing), "still paired"
isn't said: that one you do pair again. The timer also asks when the peer was busy with its own work and is warm: it
can't see the peer's cache.

`peer.turns` replaced `context.peer_turns` (no alias): rename it in config.yml.

## Limits

- A message's text up to 1 MiB, its summary one line of 200 characters.
- In the conversation, a note that wakes chi holds the text up to the tool output cap (10,000 characters by
  default); one that doesn't, up to 2,000. A longer one points at the `claude_read` / `codex_read` tool
  (`serial`, `offset`, `limit`), which pages it. A read of a number past the newest message says "No message #N
  from Claude yet: a Claude Code session is paired; its answer arrives as a note." ("a Codex session" for
  Codex); a number older than what is kept keeps "no message #N … (only the newest are kept)".
- 200 messages chi hasn't read: further says are refused until it reads them.
- The mailbox keeps every message chi hasn't taken, and the newest 50 it has.
- A continued message is cut at 4 KiB in the new link; the rest stays in the previous session's mailbox, and the
  cut says how chi reads it whole: `claude_read(serial: N, box: "<previous id8>")` (`codex_read` for Codex), which
  reads from the session this one continues.
- A `chi peer say` at the moment of a continue is refused (`being continued as <id>: say it again in a moment`, or
  busy), nothing written, rather than landing in a mailbox the carry already read (the say holds the session's
  transition lock shared); the peer runs it again.

## Continuing a session

The pairing follows the chain, and the peer does nothing:

- a continue copies each pairing to the new link as it is (the address, who paired, when), so chi's next send goes
  to the same Claude or Codex session, with the new id in its header;
- a say, pair, unpair or `ls` to the old id runs on the chain's live link, and the say's line says so
  (`session continued as <id8>: answer there`); a pairing the continue couldn't copy (a chain an older chi
  continued) is refused as before, naming the live link, and the skill pairs again there;
- the messages stay with the previous link, and those it hadn't read (never taken, or held or noted and not yet
  read by a turn) reach the new link as **one** note, each text in its peer block.

An answer chi asked for that reaches a new link before its first turn waits as a note, held `before a turn`, as it
does for any link with no turn yet (a Continue with no prompt): the user's first message lets chi read it.

## Codex's sandbox

Codex's default sandbox writes only where its config allows, and `chi peer pair` and `say` write the mailbox:

```toml
[sandbox_workspace_write]
writable_roots = ["<state>/samagotchi/mailbox"]
```

`/codex install-skill` shows the exact line and makes the folder, so the root exists when Codex restarts. A config
from an older skill names `…/samagotchi/context`: change it. A say from inside the sandbox can't start a stopped
worker; it prints "couldn't be started from here", and chi reads the message at its next start.

## Who can write the mailbox

The mailbox is `<state>/samagotchi/mailbox/<session id>/<peer>/`, apart from the sessions folder: the only folder a
sandboxed peer writes, so it holds nothing chi trusts. chi's own record of each message (the receipts) is in the
session's own folder, written only by its worker. Every message file is checked before it is read.

The say is unauthenticated, as a context push is: any process that can write the mailbox can send as a peer. A
writer of the mailbox folder can also plant a file with the largest serial and use up a peer's serials (later
says then fail with "serials are used up"); the folder's writers are trusted that far, as they can delete its
files. chi's own tools can't write there (the `chi-mailbox` guardrail), and a shell command naming it asks.

## Upgrading from an older peer bundle

The claude-peer and codex-peer bundles paired through two attached context sources (`<peer>-inbox`,
`<peer>-outbox`). That is gone, with no compatibility:

1. `chi update` (or `chi bundle upgrade claude-peer`); an older bundle that still declares `chi.peer_source` fails
   to load with "upgrade this bundle", and chi starts without it.
2. In Claude Code: `/claude install-skill`, then **Replace**; in Codex: `/codex install-skill` and change the
   `writable_roots` line.
3. Pair again. Until then `/claude` says "paired the old way: pair again", and a push to an old `claude-outbox`
   source is an ordinary context note.
