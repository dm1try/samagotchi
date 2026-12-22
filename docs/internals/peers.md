# Peers: the mailbox, the receipts, the mail path

The user side is [peers.md](../peers.md). A peer's messages are their own layer, not attached context: a
context source is "a source with one latest text you can read"; a peer is communication with rules (every
message kept, in order, each with a receipt). Nothing here is shared with `ContextSources` but its text limits
and `RE_RE` (a send ref).

## The two stores

`PeerOutbox` is chi's temporary outgoing store for peers collected by hooks: session-owned message files, with
waiting and offered flags outside the mailbox. An `ended/<peer session>/<chi id>` flag holds the turn id for a Vibe
turn-end offer; its next `post_agent` reads and removes it, while a later run removes it if stale. Undelivered messages
copy to a continue; unpair and deletion clear them.
`chi peer mail NAME` resolves presence pointers to live chain heads and checks each link's address. A `pre_agent`
offers waiting messages; `pre_llm` or `post_agent` confirms only the same turn's offers. Another turn reoffers an
unconfirmed message. A start offer is confirmed by its same-turn `pre_llm`, even if Vibe's hook dies before Vibe reads
it, so that message can be lost and is not retried. A turn-end offer is retried.
`post_agent` offers only questions and validations, at most once per turn, and includes the answer the user saw.
An offer records `via: start` or `via: end`, so a start hand-over does not prevent one at turn end.
Continue copies offered outbox rows back as waiting while leaving the previous link intact; if Vibe is mid-turn, the
original and continued link can both hand over the same message. Its `ref` identifies the duplicate.

The install-only **vibe-peer** bundle writes the outbox through `ctx.peers.outbox_add`, with the paired Vibe session
id as its address, and renders waiting, offered and delivered states on `/vibe`. Its skill card previews the three
files it installs under `$VIBE_HOME/plugins/chi-peer/` only on a user's tap or typed `--yes`. The `pre_agent`,
`pre_llm` and `post_agent` hooks test per-session flags before starting ChiShim's absolute path; they pass their
stdin to `chi peer mail vibe`, fail open and never edit Vibe's config. The skill pairs only after a hook supplied the
session id, and answers with `chi peer say -m`. Restart Vibe after installation; `/clear` needs a new pairing.
This hook transport is temporary (mistralai/mistral-vibe#1238).

**The peer's side, `<state>/samagotchi/mailbox/<session id>/<peer>/`** (`PeerMailbox`): the only folder a
sandboxed peer writes, beside the sessions folder and apart from it.

- `link.json`: `PeerLink(peer, address, paired_at, from, peer_session)`; `address` nil: answers only;
  `peer_session` (written only when set, read by `from_h`, so a continue's copy keeps it) the peer's own session id.
  `chi peer pair` writes it whole; `unpair` removes only it (and, `Local#peer_unpair`, the session's wait and
  pairing files below). An older chi drops `peer_session` on its continue and its re-pair.
- `in/<serial>.json`: `PeerMessage(serial, text, summary, wake, re, at)`, one file per message, written whole
  (`AtomicFile`; its temp name never matches `FILE_RE`).
- `lock`: the say's, while it picks a serial and writes (`flock`, opened `NOFOLLOW`).

No head file: the next serial is `max(the newest file, taken) + 1`, and trim (by the say) removes only files at
or below `taken`, keeping the newest `TAKEN_KEPT` (50) of them, so a number is never reused and an untaken
message is never deleted. A forged file with a high serial pushes the next real one above it instead of hiding
it. No gap limit: a writer of the folder can plant a `SERIAL_MAX` file and use up a peer's serials; the folder's
writers are trusted that far (they can delete its files too). Every file is checked before it is trusted
(`PeerMessage.from_file`): its name a serial, a regular file (`lstat`, `NOFOLLOW`), its size under
`FILE_MAX_BYTES` before it is read, the serial in it its name's, the field types, the summary already one line.
A bad file is a `BadFile` with its reason. A directory link is never followed: a linked peer folder isn't
listed, `serials` reads a linked folder as empty and `post` refuses one.

**chi's side, `sessions/<id>/peer_receipts.json`** (`PeerReceipts`), written only by the session's worker, on
its loop thread: `{peers: {<peer>: {box, taken, receipts}}, peer_wakes}`, `Receipt(serial, state, reason, turn,
outcome, at)`. `peer_wakes` is `WorkerWakes#peer_in_a_row` (the `peer.turns` count), saved at each change
(`Worker::MailPart#save_peer_wakes`, given to `WorkerWakes` as `on_peer_count`: each `count!(peer: true)` and the
reset in `human_input!(interactive: true)`, all on the loop thread) and read at the worker's start; absent is 0 (a
0.192.0 file; an older worker's write drops it: a reset). `box` is 6 random hex the worker mints (and writes at once) with a peer's first message; `taken` is the
newest serial it took. The CLI and chi web only read it.

`SessionStores` rows: `link.json`, `in/`, `lock` (removal `:peer_mailbox`: a delete removes the session's
mailbox folder) and `peer_receipts.json` (`:session_files`); a continue copies `link.json` to the new link and
leaves the rest with the previous one (below).

## Who is here: `PeerPresence`

`<state>/samagotchi/mailbox/.here/<peer>/`, inside the mailbox root on purpose (the one folder a sandboxed peer may
write; the `chi-mailbox` guardrail denies chi's own tools any write there; `SessionPaths.valid_id?` rejects `.here`,
so nothing reads it as a session):

- `<peer session>.json`: `PeerHere(peer, session, address, cwd, project, pid, at)`, written whole by `chi peer
  announce` only. `project` is `MemoryPaths.project_key` of the cwd, computed once; `pid` is `CLAUDE_PID` (the
  socket's file-name number as fallback). Live: the pid alive and the address a socket, and a socket named
  `<n>.sock` (Claude Code's) `n == pid` (a forged entry can't borrow a real Claude's pid, its title and its Show).
  A dead one is removed by whoever reads the folder. A live one on the same address under another session id is superseded by the announce
  (a `/clear` gives Claude a new session id on the same socket): removed, its pairing files moved, its links'
  `peer_session` renamed (`Local#peer_retag`).
- `waiting/<chi session>.json`: `PeerWaiting(session, project, at, app)`, a 10-minute wait (`WAIT_SECONDS`); `app`
  is the peer's product name as its bundle words it (`peer::APP`, "Claude Code": chi web's waiting chip, which loads
  no plugins), written only when given, read only as a String of at most `APP_CHARS` (60), else none (an older
  worker's mark has none); an `at` in
  the future or unparsable is stale, and `marks` (what an announce and `--here` pair against) skips an archived
  session's (stale on read: archiving leaves the file). **A stale wait is removed only by its session's worker** (`PeerWaitExpiry`, from
  `Worker::MailPart#expire_peer_waits` in `idle_pass`: removed, and once per wait `:peer_wait_ended`, the bundle's
  `ctx.notify` line; a session paired meanwhile, or a peer no bundle declares, gets no line), its unpair and its
  delete; every other reader treats it as absent, so the line isn't lost. A continue moves it to the new link
  (`PeerContinue#carry_waits`, keeping `at`).
- `paired/<peer session>/<chi session>`: one empty file per pairing made with a `peer_session`
  (`Local#pair_on`), never rewritten, removed by unpair and delete (the peer session's folder too once it is
  empty: `rmdir`, so a pairing written meanwhile keeps it). A resume's announce lists it and re-pairs each
  through `Local#peer_refresh` (its busy, continue and worker-age rules), only while the chain's live link is still
  that peer session's; else the file is dropped (an unpair, another Claude paired since).
- **`claim`**: an atomic rename of the wait's file (`<id>.json.claimed-<hex>`). The announce, `--here` and a row's
  Pair claim before they pair; anything but `:paired` renames it back; a pairing that paired ends the link's wait
  (and any claimed leftover of a crash). While a claim is held the mark is only its claimed file, which `waiting`
  and `marks` don't read: `claimed?` (a claimed file with a fresh `at`) is what the other paths ask, and they write
  nothing while it is true (`/claude pair`, a row's Pair, `--here`).

`SessionStores` rows: `waiting/<id>.json` (`continue: :peers`) and `paired/<peer session>/<id>`, both removal
`:peer_presence` (`RemovalPart#remove_files`), not cross-version.

**`chi peer announce NAME`** (`PeerAnnounce`): Claude Code's `SessionStart` hook. Nothing unless
`CLAUDE_CODE_SESSION_ATTENDED` is 1 (a headless or nested `claude -p` is 0; subagents fire no `SessionStart`).
It writes the `PeerHere` (superseding), refreshes its pairings (`chi <id8>: pairing refreshed`), and when it has
none takes the one fresh wait of its project (`paired with chi <id8> (<title>): …`; two or more: names them, pairs
none). Its stdout enters Claude's start context; any failure prints nothing and exits 0. Measured 0.13 s on the
Studio. Who the peer is comes from a reader returning one `PeerAnnounce::Announcer` (session, address, cwd, project,
pid, `lists_itself`, `from`, `app`): Claude's above, and Codex's for `announce codex`:

- **Codex's** (codex-peer's start hook, appended to `$CODEX_HOME/hooks.json`): stdin only. It needs
  `hook_event_name: SessionStart`, `source: startup` (never `resume`, `clear`, `compact`, `fork`), a `session_id`
  `PeerPresence.peer_session?` takes and an absolute `cwd`; then `CodexRollout.interactive_start?` on
  `transcript_path`. The address and the peer session are the thread id; it writes no `PeerHere` (no pid, no socket:
  `PeerPresence.live?` can't hold, and the TUI's hook runs in Codex's app-server daemon, which outlives every window),
  so a thread with a pairing (`paired_sessions` + `peer_refresh` `:same`) takes nothing, else the mark as above
  (`from: "Codex in <cwd>"`). Under the daemon's `CHI_REMOTE` bin/chi exits 2 first; the line's `|| true` hides it.
  An older chi with this line exits at the `CLAUDE_CODE_SESSION_ATTENDED` gate (silent).
- **`CodexRollout`** (checked on Codex 0.172.0, undocumented): line 1 of the rollout (`type: session_meta`) passes
  only with `payload.originator == "codex-tui"`, `payload.thread_source == "user"`, a string `payload.source` and
  `payload.id == session_id` (an allowlist: `codex_exec`, a subagent, anything missing fail closed). The file is
  lstat'ed (a regular file, no link followed, opened `NOFOLLOW`) and its real path must be under the real
  `<codex home>/sessions`, the codex home being the hook env's `CODEX_HOME` (the daemon's), else `~/.codex`. Line 1
  is ~19 KB (`base_instructions`), so it is read to the first newline within `LINE_MAX_BYTES` (1 MiB), never
  `PeerPresence::FILE_MAX_BYTES`. The hook fires 1–2 s after the file is born, so a missing file, a 0-byte one or a
  line with no newline yet is tried `TRIES` (10) × `TRY_SECONDS` (0.1 s), then given up silently. A headless `exec`
  boots chi and exits at this gate (~0.4 s wall, 0.16 s CPU, on the Studio).

**`chi peer pair NAME --here`** (`PeerPairHere`): the fresh wait of this folder's project (claimed), else the one
session of that project (by `project_key`, not a path prefix) a worker runs now, else exit 1 with the candidates.
A mark or live session another pairing holds (`claimed?`, or the one mark's claim lost) exits 1 rather than falling
back; a chosen session whose chain's live link is paired with another peer (another address, and another peer
session when both are named: the same socket after a `/clear` is the same Claude) exits 1 too, "unpair there
first" (owner: `--here` never replaces a live one; a pair with an id does). One whose peer is gone
(`PeerLink#socket_gone?`: an absolute socket path that is no socket now; claude-peer's `link_gone?` is the same
rule) is replaced, as `/claude pair` ends it: its pairing file dropped and a stderr line (the pair script reads
stdout's first word). A Codex thread id is never gone, so Codex keeps the refusal.
Before the live fallback (a fresh mark still pairs first), a live session of the project whose chain's link is
paired with this peer already, by this peer session or at this address (codex-peer's start hook paired it; an older
pair script passes no `--peer-session`), wins: `PeerPairHere::Found#same`, and `PeerCommand` says it paired
(`PeerPaired` `:same`, nothing written) or, when the address or peer session changed, pairs it again (keeping its
peer session when none was given). A stopped session's pairing never wins (a resumed Codex keeps its thread).
The pair scripts run it with no id (refused over a remote by the script itself); codex-peer's passes
`--peer-session "$thread"`.

**Another project** (`PeerPresence.another_project?`): an entry whose project key isn't the session's; not when
either key can't be told, nor in the same folder (a `chi project init` after the announce changes the key).
`ctx.peers.elsewhere` lists those for the cards (`PeerPairing#add_elsewhere`: a heading row and theirs, within the
card's 8 rows, which this project's fill first; kitty's `ls` is read once per card, `#panes_now`). A row's Pair looks
its id up here, then elsewhere (`#listed_entry`; two fits here are none), and one found only elsewhere needs
`ctx.user_typed?`. `PeerPresence.paired_elsewhere(peer, link, cwd:)` is the one test of a pairing: the listed entry at
the link's address, else its peer session's, when it is in another project. `Local#peer_pair` words its note by it
(whichever side paired) and `Plugin::Peer#deliver` its `folder: <chi's cwd>` line, between `ref:` and the text or
`payload:`. A peer that isn't listed (a Claude with no start hook, Codex, Vibe) keeps the plain words and bytes.

**From chi's side** (`Plugin::PeerPairing`, `ctx.peers.here/elsewhere/pair/wait/claim`): `/claude pair` (one here: pairs;
none: waits; several: waits and draws the card, rows by `ctx.card(rows:)`), a row's `pair <id8>` (claims first:
a pairing made meanwhile is named, nothing written; a wait that ended pairs anyway), `show <id8>` (the window found
live by its pid, `ctx.panes`, only under `ctx.user_typed?`), `unpair`. A bundle whose peer doesn't announce
(`announces?` false: codex-peer) only waits. The start hook (`Plugin::PeerStartHook`, `/<peer> install-hook
[--yes]`) is merged only under `ctx.user_typed?`: claude-peer's into Claude Code's settings.json, codex-peer's into
Codex's hooks.json (the bundle's `#hook_file`, `#start_hook_line`, `#hook_paragraph`, `#hook_written_line`,
`#hook_stale_tail`); `#with_hook` replaces an announce line in place, else appends a group, never reorders (Codex's
trust is `[hooks.state."<file>:session_start:<group>:<hook>"]` in config.toml, index-keyed, which chi never writes). `/<peer> start`
(`Plugin::PeerStart`) writes the wait and opens a kitty window running the peer (a pane next to the session's chi terminal, or a
background tab: the bundle setting `open_in`, [panes.md](panes.md)): it has no path of its own to pair (the
started Claude's announce takes the wait; codex-peer's first prompt runs the skill's `--here`, or its start hook
takes the wait at that prompt; `#start_needs_hook?`: claude true, codex false, and codex's opened line adds
`#start_review_hint` while its hook is current); its `PaneRef` lives
in the bundle's `state.json`, never here ([panes.md](panes.md)).

## Who is a peer

- **The worker:** `PeerRegistry`, filled by `chi.peer NAME` (`Plugin::Api#peer`, staged until the plugin's
  register returns). It alone decides that a mailbox message becomes a peer's note and may wake. A name no
  loaded bundle declared gets a `refused` receipt (`undeclared`) and `taken` doesn't move, so it is delivered
  once the bundle loads. A reload atomically swaps one bundle's names; its generation is part of the worker's mail
  signature, so previously refused mail is retried when a name returns even if no mailbox folder changed.
- **The CLI and chi web:** "paired" means `link.json` exists; they decide no behaviour.
- **The label** is `PeerMailbox.label(name)`, the name capitalised, in every process.

`chi.peer_source` is a method that raises "chi.peer_source is gone: upgrade this bundle (chi bundle install
<name> --force)", so an installed older peer bundle fails to load (`Plugin::Loader` records the failure) and chi
starts without it.

## The say

`chi peer say` (`PeerCommand`) → `SessionAccess::Local#peer_say` (`RemotePeers#peer_say` through `--remote`,
which posts `…/peers/NAME/say` with its `wait`: chi web waits, and its read timeout is the wait plus 30 s).

0. **The link it runs on** (`Local#peer_head`): the id said to, or, when it is archived, its chain's first live
   link (`SessionChain::Links#first_live`, `InboxDelivery::Head`'s walk; only an archived id lists the sessions).
   Every step below is keyed on that link, never on the id asked (its `taken`, its receipts, its worker, its hold),
   and a received say's `PeerSay#forwarded_to` names it (on the wire; the line ends `· session continued as <id8>:
   answer there`; an older client drops it and prints the old line). One hop: a link continued again meanwhile is
   refused as continued. `peer_pair` (`PeerPaired#forwarded_to`), `peer_unpair` (the asked link's pairing and the
   live link's, `PeerUnpaired`) and `peer_list` walk the same way; `chi peer ls` resolves with the access's `head`
   (chi send's, also through `--remote`) and names the link. chi web's `GET …/peers`, the chip's feed, stays on
   its page's session.

1. Refused before anything is written: no session, continued (with the next id), no `link.json` (on a link
   reached from a continued id: `:continued` naming that link, the words the 0.192.0 skills pair again on), a live
   worker without the `peer_mail` Bridge feature (`WorkerLink.live_features`, read only), `UNTAKEN_MAX` (200)
   untaken messages or noted receipts.
2. Under a shared hold of the session's transition lock (`SessionChain::Sharing.under`, `Local#moved_on`), the
   continued check again, then the delivery (step 3): a continue holding the lock (from after its recap through
   `PeerContinue`'s carry) refuses the say `:continued` naming its new link (the line `this session is being
   continued as <id>: say it again in a moment`, `in_flight` on the wire, saved or not), any other holder names a
   saved successor, or `:busy` (`SessionTransition::Busy`'s words) when there is none. So a say never lands
   in a mailbox the carry already read (N1). The pairing is read again inside the hold: a continue saves its new
   link, then copies the pairing in its `before_spawn` holding the link's lock, so a say meanwhile is busy, never a
   refusal that sends the peer to pair again. The feature probe before and the receipt wait after stay outside the
   hold; the delivery's worker start (`resume_session`, a spawn) is inside it. A delivery the row's own hold
   refused (`Hold.under`) reads as `:continued` (its successor named) or `:busy`, not as no such session.
3. `InboxDelivery.deliver(:peer)` (`WakePolicy::ROWS[:peer]`, the push row; `START_EVENTS[:peer] =
   :peer_woke_session`): a session gone or being deleted refuses before its block writes. Inside the block:
   the lock, the serial, the write, the trim. The block's "asks for a worker" is the message's own `wake`: no
   `context.wake`, no 10-minute window.
4. The line (`PeerSay`): what the say saw at once (a running turn, a stopped or archived session, a one-turn run,
   a failed start), else a receipt read every 250 ms within the wait, then the peer's other held receipts.

`chi peer pair` makes the old-worker and continued checks too, on the link step 0 reached, with the same sentences
(`PeerPaired`), and writes `link.json` under the same shared hold (`:continued` in flight, `:busy`). A context push into the session's own
source does too (`Local#context_push`: 410 `context_continued` with `in_flight`, 423 `context_busy`). The continued
words are `SessionChain::Continued`'s, one wording for every refusal of a continued link ("this session" in a
peer's line: the installed skills look for `this session was continued as <id>`). Wire: an older chi `--remote`
reads a busy say or pair as a refusal with its detail, a busy push as `answered 423 context_busy: …`.

## The worker's mail path

`WorkerInbound#absorb_mail(hold:)` (`worker_inbound/mail.rb`), a fourth inbound kind, from `Worker#pass` (before
`absorb_context`), `run_prompt`'s before-turn absorb and `Worker#left`; never in a one-shot run. `hold:` names
why a wake can't run: `:queued`, `:exit`, `:leaving`, `:before_turn` (nil: it may).

- **Change detection:** names and mtimes of each `<peer>/in`, each pass.
- **Which folders:** every `<peer>/in`, whatever its `link.json` (the link gates the say only).
- **Order:** by `at`, then peer name, then serial. One note each: id `peer-<name>-<box>-<serial>` (the box keeps
  a fork's seed notes from hiding its own third message), source `peer <Label>`, the `peer` hash (`PeerNote.payload`
  plus `box`; its `verdict` is `PeerNote.verdict_of`, the one parser `…/peers` answer rows use too, and with a verdict
  `said`, the summary without it, `PeerNote.said`, for the web's peer row), its text by `PeerNote.body` (a wake note up to the tool output cap, a plain one up to
  `PeerNote::HELD_CHARS`; over it, `PeerNote.message_text` points at `<peer>_read(serial: N)`).
- **Wake:** the batch wakes when a message in it asked, `peer.turns` is above 0 (else `held: off`), the caller
  gave no `hold:`, the cache isn't cold (else `held: cold`, below) and `WorkerWakes#wake_hold(peer: !agreed)` is nil. The turn starts at the batch's last note;
  its wake line, its origin (`peer:<name>`, `ClientId::PEER_PREFIX`) and the count come from the newest message
  that asked; an agreeing one (`VERDICT OK`) counts toward `session.max_wakes` only. In the start grace nothing
  is taken and `mail_wake_waiting?` joins `idle_wait`'s check.
- **Order of writes:** the notes, the session save, then the receipts (`PeerReceipts#absorbed`), then a
  `:chips_updated` with `peers: true` (The receipts' calls, below): the notes' `:context_added` went out before the
  receipts, so an open page reads `GET …/peers` again on it (its chip's list says held, noted, woke). A crash between
  the save and the receipts: the next pass finds the notes already there (ids dedupe); a turn-start note with no
  receipt is put back plain, wakes pause and its receipt is `held: paused`; no second wake turn. A batch with a
  note already in the conversation doesn't wake.
- **An unreadable file** (a transient read error) raises and the batch retries on the next pass; a bad file's
  contents are refused as `invalid` and move `taken`.
- **The cold hold** (`MailPart#cold_hold?`, `PeerCold`): none of the batch's asking messages is an answer chi asked
  for that doesn't agree (`PeerCold.asked_for?`: its `re` is a `sent` row of `peer_exchanges.jsonl` for that peer,
  in this session or `Session#continues`, that no earlier message of the peer's claimed, as `PeerExchanges.joined`
  pairs them: one answer claims a send, so an old or repeated `re` is held; a log that is there and can't be read,
  `PeerExchanges.read!`, counts as asked), and `PeerCold.cold?`: the host keeps a
  TTL'd cache (`Engine#remote_cache_ttl`: the chat adapter's `cache_breakpoints?`, a remote Claude model's chat
  requests, through `OpenAIChat`, or `AnthropicMessages` with a dialect whose breakpoints weren't refused; `PromptCache.ttl_seconds`;
  nil on a local model), `Session#last_turn`'s `ended_at` is older than it (a `ContinueOffer` stamp or a failed
  turn's taken as it is: never earlier than the last request), and `analytics.json`'s `context.used_tokens` is above
  `PeerCold::FLOOR_TOKENS` (20,000). No `ended_at`, no count or an unparsable time: warm. Side requests (recap,
  `ctx.ask_model`) go through `IdleClient` with no breakpoints, so they neither read nor refresh the cache: the
  turn's end is the cache's last refresh. Its one-time notice is its own (`WorkerWakes#notice_peer_cold!`, reset by
  interactive input), apart from the budget's. The notices' once-flags are the worker's, not saved: a new worker
  (an idle exit, a restart) can say a held message once more, though the count it reads (`peer_wakes`) is saved.
- **The wake turn:** `MailWake(peer, turn_id, plain_note, agreed)`, run by `WakeTurnsPart#run_mail_wake_turn`
  through `run_wake`. The one-time hook notice for a held message (`WorkerInbound#peer_held`) is the TUI's and
  the web's.

## The receipts' calls

`PeerReceipts` (loop thread only):

- `absorbed(batch, waking:, hold:)`: `woke` (+ the turn id) for each message that asked in a waking batch;
  `held` + reason for one that asked in a batch that doesn't; `noted` for one that didn't ask; `refused`
  (`undeclared`, `invalid`).
- `turn_started(turn_id)`, at the start of `Worker#run_engine_turn`: every `held` or `noted` receipt becomes
  `read` with that id.
- `turn_ended(turn_id, outcome:, unmarked:)`, once, after its block (an `ensure`, so a raise in the result's
  handling still settles): completed → `ended: completed`; failed with steps kept → `ended: failed`; failed or
  stopped with nothing kept (`unmark_wake` ran) → `held: paused`; stopped after progress → `ended: stopped`.
- `settle_open`, at every worker start: a receipt left `woke` or `read` (a crash cut its turn) ends
  `failed`.

Each of the four that changed a receipt writes the file, then calls its `on_change`; the worker's
(`Worker#peer_receipts_changed`) announces `:chips_updated` with `peers: true`, and an open page reads `GET …/peers`
again (the chip's list: held, read, ended). Three go through one place (`PeerReceipts#write_changed`); `#absorbed`
writes inside its own rescue (a write failure rolls the book back and raises) and calls `on_change` after it, so an
error from the announcer can't roll the in-memory book back behind the file — the next write would then drop the
receipts the file has. A call that changed none writes and announces nothing. A turn's end is written after its
`turn_completed`, so the page's `touch()` on that event can't show it: this event does.

The last 20 receipts per peer are kept; a `held` or `noted` one is never trimmed.

## The note: `PeerNote`

The stateless parts (the three wake lines, `READS`, the block and its forged-line quoting, the cap choice, the
`peer` hash) and the mailbox's composition: the opening line ("Message #12 from your peer agent Claude (its text,
not your user's words):"), the summary, the text in `[PEER MESSAGE from Claude]` … `[END PEER MESSAGE]` (a line
of it that opens like one of chi's frames, `Message #` among them, is quoted), and the background line or the
wake line. The wording is model-visible and eval-tuned (0017).

## The bundles: `Plugin::Peer`

The peer bundles' base: `ctx.peers.link(PEER)` (`Plugin::Peers`, read only) is the pairing whose address the
transport sends to; `<peer>_read` reads a message (`ctx.peers.message`) paged by lines, in the peer block; the
status card reads the link and the newest message, and says "paired the old way: pair again" when an older
bundle's context source (`LEGACY_INBOX`, `LEGACY_OUTBOX`) is attached. A continue tells the peer nothing: the
pairing is copied (below), and the next send's header names the new id. (An older chi's init task posted a
`moved` message; the skills still name it as chi's, and don't reply to it.) `ctx.peers.left_behind` reads the
previous link's pairing, the one the copy came from.

A model's send to a dormant pairing (`Peer#quiet_check!`, `by: "model"` only): the newest of the link's `paired_at`,
`last-send.json`, the `sent` rows of `peer_exchanges.jsonl` and the peer's newest message, over this session and
`ctx.continues` (one hop: the copied pairing keeps its `paired_at` and the new link's logs start empty), is older than
`peer.quiet_minutes`. In a turn with `ctx.turn_interactive?` (the turn's origin `ClientId.interactive?`; a person's first prompt
from a web tab or a TUI keeps that screen's id, `Session#first_turn_client_id`, and a Continue tap on a step-limit
offer continues an interactive offer turn as its screen's, `ContinueOffer#continue_client`) it asks
through `ctx.ask_user` (Send tagged `:spend`); in any other turn `ask_user` would block with nobody to answer
(`QuestionDesk` waits with no timeout), so it raises `SendError` at once. A Don't send (or no answer) is remembered
until the next `before_turn`. The tools' descriptions don't change (no prompt rebuild).

The skills (`scripts/chi-peer-SKILL.md`) say an answer from a file (`$TMPDIR/chi-peer/answer-<ref>.md`, `chi peer
say … < file`): a say refused with "try again" is run again as it is; after a `#N received` line or a failure with
no line it is not (a say has no idempotency key, so a second run writes a second message).

## A continue: `PeerContinue`

`SessionContinue::CARRY` step `:peers` (its store `:peer_mailbox`, its file `link.json`), in the new link's
`before_spawn` (both workers down): first each pairing of the previous link is copied to the new one as it is
(`PeerMailbox.carry_links`: `address`, `from` and `paired_at` kept), whether or not anything is unread; then the
previous link's messages never taken and those whose receipts are still `held` or `noted`, in the worker's order,
become one note in the new link (`NOTE_SOURCE` "peer messages"), each text in its peer block and cut past 4 KiB,
within the inbox's note limit; a cut text ends pointing at `<peer>_read(serial: N, box: "<previous id8>")`, which
`Plugin::Peers#message` reads from the link this session continues (that id's first 8 as the box; one hop, this
session's own chain only). Each part is best effort (logged, the link starts
without it). The previous link's mailbox, `taken` and receipts are only read, so there is no undo: the copies are
in the new link's mailbox folder, which a failed continue's delete removes (`discard_failed_link` →
`delete_session` → `:peer_mailbox`). The previous link keeps its own `link.json`. Forwarded answers that name a
send of the previous link (`re`) show in the new link's chip as an answer with no send (its `peer_exchanges.jsonl`
starts empty).

## chi web

`Web::PeerRoutes` (all the `peers` action, only the owner's role's; a participant gets 403):

- `GET …/peers` → `{peers: [{name, label, paired_at, from, address, can_send, messages, exchanges, waiting}]}`: one
  row per mailbox folder (`PeerRoster`), and one per peer this session waits for, with `waiting: {until}` and, when its mark
  names one, `app` (a fresh wait only: `#waiting_rows`; the page's waiting chip, `peer_wait.js`), its newest 20 messages with their receipts and `words`
  (`PeerRoster.state_words`), and `exchanges` (`PeerExchanges.joined` over chi's sends and the messages as answer
  lines). A Vibe send still in `PeerOutbox` adds `held: true` to its exchange and the peer row's `held_count` totals
  pending sends; other peers' rows are unchanged. No text.
- `GET …/peers/NAME/messages/SERIAL` (the text and its receipt); `DELETE …/peers/NAME` (Unpair, and the waiting
  chip's Cancel: `Local#peer_unpair` ends the wait too; `waited: true` says one ended); `POST
  …/peers/NAME/pair` and `…/say` (the remote's; the say waits here).

The page's peer chip is fed by `GET …/peers` alone ([web-frontend.md](web-frontend.md), The peer exchange).
