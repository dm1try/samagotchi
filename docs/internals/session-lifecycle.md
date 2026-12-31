# Session lifecycle

There is no persisted lifecycle enum. A state is derived from the session file, sidecar files, locks, and the worker
link: `SessionLifecycle.read(id)` (`session_lifecycle.rb`) reads them once (`WorkerPresence` with its link looked at,
never unlinked, and `ContinueIntent.in_flight`) and names the first of its 15 states whose facts hold (Derived states).
The same session can satisfy more than one fact (archived while its worker is leaving); the precedence picks one. Two
deciders read `SessionLifecycle`: `restart_session`'s precheck and a schedule's busy check (`Schedules#busy_cell`;
Allowed operations). The others still read their own
subset of the facts in their own order, and what each answers per state is `ALLOWED` (Allowed operations), pinned by
the characterization matrix. The session file layout and user-facing session behavior are in [Sessions](../sessions.md); the Worker and
SessionManager boundaries are in [Architecture](../architecture.md) and [Engine internals](engine.md).

## Facts and markers

| Fact | Writer and removal | Cross-process readers and how they see change |
|---|---|---|
| `<id>.json` `status` | `Session#save` writes the session snapshot; the owner is the normal writer. `Session#load` (and `summary_from_file`) overlays `stopped` as `stopped` without rewriting the file; the file's status is kept in `Session#loaded_status` (not saved, nil for a session built in memory). | `SessionRow` and `SessionAccess::Local` read saved turn status; stop cancellation, restart fallback, and archive refusal also use it as a busy hint. Readers reload the file; the hub refreshes rows on its tick. It is turn state, not proof of liveness. The session hub shows `stopped` only in a stopped state (`STOPPED_STATES`): `Web::SessionSummary.shown` derives the state from the facts, and a restored file whose own status says `stopped` stays stopped everywhere. |
| `messages-<gen>.jsonl` (a split session's conversation) | `Session#save` through `SessionMessages::Store`, the owner as for `<id>.json`: an append to the generation `<id>.json`'s `messages_log` names (cut to its committed `bytes` first), else a new generation (`File::EXCL`) then the metadata, the generation's bytes synced first (`SessionMessages.sync!`); `chi sessions migrate` converts an inline file under the session's transition lock (kind `migrate`) and its `owner.lock` (kind `migrating`), the generation synced (`SessionMessages.sync!`: `F_FULLFSYNC` on macOS, else `fsync`) before the metadata names it. A replaced or uncommitted generation is a stray a later save or the lazy retention sweep removes after `STRAY_GRACE` (60 s). Deletion removes it with the session directory. | Readers parse `<id>.json` and read exactly the committed bytes of the generation it names (`SessionMessages.parse`/`.load`); one gone since is read again from a fresh `<id>.json`, once, then fails closed. Every save renames `<id>.json`, so the hub's `[mtime, size]` key sees an append. |
| `starting` (`{pid, at}`) | `SpawnPart#spawn_session` marks before the first session file; `#spawn_worker_for_session` marks around `Process.spawn`; `#claim_start` claims with `StartingMarker.claim`. Failures clear it; `Worker#start` clears it after acquiring `owner.lock`. A stale/dead marker is taken over after 60 seconds or when its pid is gone. | `WorkerPresence`, resume, archive, delete, and retention read it directly; `WorkerPresence` checks age and pid. The session hub also refreshes presence. The atomic hard-link claim arbitrates competing starters; there is no event notification. |
| `owner.lock` and `leaving_at` | `OwnerLock.acquire` creates the file, takes its exclusive flock, and writes `{pid, kind, started_at}`; `OwnerLock#mark_leaving` adds `leaving_at` and `leave_wait`; `#release` unlocks and closes but leaves the file. Deletion removes it with the session directory. | `OwnerLock.owner` probes the kernel flock, then reads the record. The kernel releases the lock on process death; the record alone does not establish ownership. Presence and `WorkerLink` decisions probe it; hub presence refreshes poll it. `leaving_at` marks a worker leaving that still holds the lock for leave work: it is written with the event log held, just before the Bridge's intake closes, on every way out (the leaves' `Worker#close_intake_leaving`, and `Worker#teardown`'s before `Engine#shutdown`), so a closed port never reads Live. Marked twice (a leave's, then the teardown's `Worker.teardown_leave_wait`, the sum of its shutdown waits), the later end wins, and `OwnerLock.await_release` waits for a later mark it sees. Kind `migrating` is `chi sessions migrate` converting the file (`StorageMigration`, milliseconds): a delivery's decision after its write and a leaving worker's respawn read the presence once it is gone (`WorkerPresence.settled`, up to `OwnerLock::MIGRATING_WAIT` 5 s; still held then, `WakePolicy#decide` reads it as `:starting`), a worker taking the lock waits for it as long (`WorkerBoot#owner_lock_for`), so a resume reads it as no owner and spawns (`resume`, `claim_start`), a delete, the delete sheet, an archive and a schedule's busy check wait for it as long (`OwnerLock.settled`) and then read the session as it is after the conversion — one still held they refuse as a migration (`OwnerLock::MIGRATING_BUSY`), never as a worker's — a stop never signals it, and `WorkerLink` reads it as `Starting` (`booting`). Never refused as `deleting`. |
| `bridge.json` | `Bridge#write_sidecar` publishes the worker endpoint; `Bridge#remove_sidecar` removes its own sidecar when stopping. A crash can leave it behind. | `WorkerLink.resolve` combines the sidecar with `owner.lock` and pid; a sidecar alone is stale. Readers waiting for a worker poll `WorkerLink.resolve`; a stale unlink rechecks the owner and removes only the unchanged file. Live clients see worker events over Bridge SSE. |
| In-memory exit claim | `Worker#exit_request` uses `WorkerExitClaim#claim`, `#accept`, `#release` and `#forget`; `#stopped!` records the last stop-all. It dies with that Worker. | Only that worker's threads read it; the Bridge's `/exit` and the loop coordinate through the Engine event lock, not a cross-process file. |
| `stopped` | `SessionManager#stop_session` calls `Session.mark_stopped` under the session's transition lock (kind `stop`, "Stops, archives and the ring wake"); `SpawnPart#resume` and delivery's `#start_for_send` clear it with `Session.clear_stopped` when starting for a person. Session-directory deletion removes it. | `WorkerPresence`, the worker startup/signal paths, and `Session#load` check the marker. It is read from disk on a decision (and on the hub refresh); no worker event is required. Its timestamp is compared with `starting.at` so a stop cancels an older start, not a later resume. |
| `archived` | `ArchiveStore.archive` is called by `SessionManager#archive_session`; `ArchiveStore.unarchive` is called by `#unarchive_session`, `SessionContinue#undo_failed_continue`, and the chain-delete undo/revival paths. Session-directory deletion removes it. | Lists, chain resolution, delivery, schedules, retention, and `WorkerPresence` call `ArchiveStore.archived?` against the file; changes are seen by the next read or list refresh. |
| `continue.lock` and `continue.json` | `SessionTransition` is the only code that flocks `continue.lock`: a continue takes it exclusively after its recap, for the previous link and the new link's reserved id at once (`SessionContinue#with_lock`: `exclusive`, `LOCK_WAIT` 10 s a try, then `Refused :transition_busy`), a user's link or chain delete takes it exclusively for its whole run (`SessionChain::Delete`, kind `delete`, `LOCK_WAIT` 10 s), the schedule prune, the retention sweep and a leaving worker's empty or scratch delete try it once (kind `delete`), `chi sessions migrate`'s conversion of a session tries it once (kind `migrate`, before its `owner.lock` held as `migrating`; `StorageMigration`), a stop takes it for its turn cancel, mark and TERM (kind `stop`, `STOP_LOCK_WAIT` 10 s for a short hold, a continue naming its new link, a delete or an archive refused at once; a worker stopping its delegates tries once), an archive for its task stop and markers (kind `archive`, `ARCHIVE_LOCK_WAIT` 10 s), a ring's wake holds it shared across its check and resume, crash repair tries it once (`try_exclusive`), an exclusive holder records its kind in the file while it holds it (`holder`, which `Busy.held` reads), arrivals and readers that must exclude a continue take a nonblocking shared hold (`shared`: each `WakePolicy` row's `hold`, taken in the seats), and previews probe it (`held?`). `ContinueIntent#write` records the successor before archive and updates the archived ids after; failed-continue cleanup removes the intent. The lock file remains until session-directory deletion; a continue that ends before its new link is saved removes that link's reserved folder, and the previous link's lock when the link was deleted meanwhile (`SessionTransition.forget`). | Every `:shared` delivery (sends, every turn sender, pushes, peer says), peer pairs, context adds/removes/pushes, invites, schedules, the delete preview, `SessionLifecycle.read` (`transitioning`) and `ContinueIntent.in_flight` (through `SessionChain::Successor`) inspect the lock and intent. flock coordinates the live transition; readers reload the JSON. An intent without a held lock is a crashed continue, not an active one; so is one whose successor is neither saved nor held (a continue holds both), and one under another kind's hold (a delete, a stop, an archive: `SessionTransition.other_than_continue?`). |
| `parent.json` | `Session#reparent` writes the override when `ChildMove` moves a child. Session-directory deletion removes it. | `ChildReports` resolves the current parent when routing a ring; the worker reads the override when loading its parent. Readers reload the file; it is not an event stream. |
| `reminders.json` | `Worker::LeavePart#carry_reminders` writes it for an asked restart, or removes it when stopped/no successor; stop, archive, and a stopped restart also remove it. `ReminderCarry#take` reads and removes it at worker start. | Only the next worker restores it into its Engine. It is a one-shot hand-off, not polled state; the session id, 120-second window, and stop marker are checked before restore. |
| Pending `input/`, `children/`, and `notes/` | `SessionInbox.write_input`, `#write_ring`, and `#write_note` write the files. A worker claims input and notes by atomic rename to `.processing`, then removes or settles them; a claimed input goes only once the session file has its text (a turn's first save, a merge's save), one its worker crashes on before its turn goes back to wait, once (`WorkerInbound#take_input`), and one a dead worker left is settled by the next owner, under the lock, before its first turn (`LeftInputs`: run, recorded as merged, deleted, or shown); rings are consumed by `ChildReports`. Session-directory deletion removes all three. | The worker checks input around turns and on its idle loop; rings and notes are checked by worker wake/absorption paths. The file is the durable queue; Bridge SSE can announce a live turn, but the worker's file scan is the fallback and recovery path. |
| Turn checkpoint and pending question | `TurnCheckpoint` writes the running turn overlay at iteration boundaries and clears it at settlement/end; `QuestionDesk` updates `Session#pending_question`, persisted by `Session#save` and cleared on answer/settlement. | The next worker settles a checkpoint on startup instead of replaying the dead turn. Session readers and Bridge snapshots read the pending question; answers go through the live Bridge when present. These are session data, not liveness locks. |
| `scratch` | `SpawnPart#spawn_session` saves the flag in the session file. There is no separate marker; terminal/worker cleanup deletes the scratch session. | Inbox wake policy and worker boot read the session field. Scratch sessions are not resumed by ordinary delivery; their worker is removed when its terminal leaves. |

`SessionStores` registers cross-version sidecar ownership and removal with the session directory. The lists above focus on
the lifecycle facts; deletion takes the session's `owner.lock` as `deleting`, rechecks `starting`, then removes the JSON
and entire sidecar directory.

`PeerOutbox` messages live in that sidecar; its separate waiting and offered flags are also removed on deletion.
A continue copies undelivered messages to the new sidecar as waiting, leaving the previous records intact.

## Derived states

`SessionLifecycle::STATES`, in precedence order (the first whose facts hold wins), as `Reading.derive` names them from a
`WorkerPresence` read with its link (`SessionLifecycle::Reading`: `state`, `presence` (also `facts`), `continuing`).
These are reader labels, not stored values:

| State | Facts that produce it |
|---|---|
| `absent` | No session file; a leftover sidecar directory may still exist (its facts are ignored). |
| `tui_owned` | `owner.lock` held with kind `tui` (a one-shot `chi -p --non-interactive` owns it): an in-process one-turn host, not a worker. Wins over a stop, a start, an archive. A schedule skips it in both modes (the run's words, code `owned_by_tui`). |
| `deleting` | `owner.lock` held with kind `deleting` while the session's files go (`WorkerLink` reads it as `Starting`). Every delivery is refused (`WakePolicy`'s `:deleting`); restart refuses it (`deleting`); a schedule skips it ("the session is being deleted"). |
| `stopping` | A worker holds the lock and the `stopped` marker exists, whatever its link. |
| `skew` | A worker holds the lock and its sidecar speaks a newer protocol (`WorkerLink::Skew`); a schedule skips it with Skew's short words. |
| `leaving` | The worker is closing (or closed) its Bridge's intake and still holds the lock (`leaving_at`, `WorkerLink::Leaving`): marked just before the intake closes, on every way out. |
| `booting_stuck` | A worker has held the lock past `WorkerLink::START_LIMIT` without its sidecar (`Starting`, stuck). |
| `booting` | A worker holds the lock without its matching sidecar yet (`Starting`); also an owner of unknown kind (a lock record still blank after `OWNER_READ_ATTEMPTS`). |
| `live` | A worker holds the lock and its sidecar matches it (`WorkerLink::Live`). |
| `stopped_starting` | No owner; the `stopped` marker and a fresh `starting` marker (archived or not). |
| `stopped` | No owner; the `stopped` marker (archived or not). |
| `archived_starting` | No owner, no stop; `archived` and a fresh `starting` marker. |
| `starting` | No owner, no stop, not archived; a fresh `starting` marker names a live starter. |
| `archived` | No owner, no stop, no start; `archived` has `archived_at`. |
| `idle` | The session exists with none of the above. |

The compound states exist because the deciders disagree on precedence: owner first (WakePolicy, resume, archive,
delete) or stop first (a schedule's busy check, a terminal's attach); WakePolicy reads archived before starting. Facts
that are not states: `continuing` (`continue.json` names a successor and `continue.lock` is held: only a send's and a
schedule's link resolution reads it), `transitioning` (`continue.lock` held by anyone: `SessionTransition.held?`;
any state can be held, so it is a fact beside the state, and `SessionLifecycle::TRANSITIONING` holds its cells), a stale sidecar (`WorkerLink::Stale`: a crashed worker's leftover, reads as
the no-owner state), and the other crashed leftovers (a checkpoint, a `.processing` file, an unlocked continue intent).
`SessionLifecycle::CANONICAL` holds the fewest facts per state, each deriving back to it; `stopping` is a worker whose
Bridge answers, with a stop, and `stopped_starting` a start marked before the stop.

A read costs what `WorkerPresence.read(link: :look)` costs plus a `continue.json` stat: idle about 8 probes and one
flock, no JSON (~20–50 µs); a live worker adds the owner record and `bridge.json` (~0.1–0.2 ms); a continue in flight a
lock probe and its JSON. The worst case is `OwnerLock.owner`'s blank-record retry (0.1 s).

## Allowed operations

`SessionLifecycle::ALLOWED` (`session_lifecycle/allowed.rb`) is `{op => {state => cell}}`: every operation in every
state. A cell is `:go`, `:wait` or the decider's own refusal reason; `SessionLifecycle.verdict(op, cell)` reads it as
`:go`, `:wait` or `:refused` (resume's `live` and `starting` wait, restart's `fallback` goes).

- **Delivery columns** (send, note, push, ring, fresh_verdict, leave, schedule, plugin, delegate, participant,
  agent, automatic) are generated at load from `InboxDelivery::WakePolicy::ROWS`, unchanged: each row's `decide` on
  `CANONICAL[state]` (a worker asked for, no scratch file), `:start`/`:live` as go, `:starting`/`:stopped`/
  `:archived`/`:none` as wait, `:gone`/`:owned`/`:deleting` as themselves. `:off` and `:scratch` are op-local.
  `deleting` refuses every kind: `WakePolicy#refusal` before the write (nothing written), `#decide` after it (a
  delete that took the lock between the two). What each kind does then: a turn delivery (`deliver_turn`, any sender)
  answers 409 `DeliverResult::DELETING` ("the session is being deleted") and after its write takes its file back
  (`SessionInbox.withdraw`; a file a worker claimed meanwhile stays delivered), also when the session went while it
  wrote (and a folder the write made again goes); a note is a gone session's (`Session::NotFound`, its note taken
  back); a ring, a push and a fresh verdict are refused before their write as for a gone parent (a push records to
  its source's folder as for a gone session), and `wake_for_report` answers `:deleting`; a leave's respawn drops
  (`why: deleting`).
- **While a transition holds the lock** (`SessionLifecycle::TRANSITIONING`, read by `allowed(op, state,
  transitioning: true)`): every delivery whose row holds `:shared` is `:busy` in every state (refused before its own
  checks, nothing written; `:continued` instead when the holder is a continue naming its new link, a resolution fact
  as `continuing` is); a `:none` row answers its state's cell. Generated from the rows' `hold`, plus
  `TAKES_LOCK`: a stop takes the lock itself (`stop_session`, exclusive: `:busy`, nothing marked) and so does the
  ring's column, which is a ring's wake (`wake_for_report`, shared: `:busy`, the ring left on disk; the ring's own
  write, a `:none` row, still goes in). The other literal operations read none (archive's column is `archivable!`,
  its checks; `archive_session` takes the lock after them).
- **Literal columns** (`LITERAL`): resume (`resume_session`), restart (`restart_session`: `stop_marked` in every
  state with the stop marked: stopping, stopped, stopped_starting; refused for an agent's restart and an update's,
  started again for a person's, the op-local `start_stopped:` branch below), stop (`stop_session`),
  archive (`archivable!`), delete (`release_for_delete!`, without a stop), sched_chain and sched_same
  (`Schedules#busy_reason`; `worker_busy` is "its worker is starting or leaving", `deleting` the delivery's "the
  session is being deleted", `worker_newer` `WorkerLink::Skew#short_message`) and attach
  (`TerminalUI::LocalLink#live_worker`: `gone_stopped`, `gone_worker_newer`). They assume neutral op-local facts: not
  scratch, saved status idle, no `input/`, no question or offer, not SIGSTOPped, features restart and activity, an idle
  worker with no streams. Absent's delete and schedule cells are unreachable (a gone session is refused first).

Link resolution (`InboxDelivery::Head.resolve`, `Schedules#target_of`) stays outside: the cells are the link's own.

The running-tasks check of a user's delete and archive (`SessionManager::RunningTasks`, `tasks_running`) is op-local,
not an `ALLOWED` cell: it reads the transcript and each `task.json`, not the lifecycle's facts, and runs after the
lifecycle refusals (`refuse_protected!`, `archivable!`), before the worker is stopped.

`restart_session` is the first decider migrated to the table: its lifecycle precheck is `SessionLifecycle.read` (the
owner read through `session_owner`) and `ALLOWED[:restart]`: `owned_by_tui` raises `OwnedByTUI`, a refusal cell
raises `RestartRefused` with it as the reason (`starting`, `not_running`, `stop_marked`, `deleting`), `fallback` goes to
`restart_fallback` (skew, a stuck start) and `go` asks the live worker. Its op-local checks stay where they were: the
SIGSTOP check (`:stopped`, the worker's pid: a different condition with its own words, before the table's refusal),
the worker's `restart` feature, the Bridge's reply and the fallback's holds. The `start_stopped:` branch is op-local
too (the table's `stop_marked` cell names the state; the caller picks the answer): a person's restart (the CLI when
`AgentCaller` finds no agent, the web's `POST …/restart` unless its body says `"start_stopped": false`) on a
`stop_marked` cell, after the SIGSTOP check, calls `resume_session` (the stop cleared, a worker spawned) and awaits
any live Bridge (`Restarted#was_stopped`); a stopping one first waits `wait_for_owner_release` (`STOP_WAIT`), else
`RestartRefused :still_stopping`. A scratch session keeps the refusal; `Web::UpdateOps#restart_one` passes none (an
update never undoes a stop). The matrix still drives it, so its
column is pinned against the precheck and the op-local paths together.

A schedule's busy check (`Schedules#busy_reason`, `schedules/busy_part.rb`) is the second: it reads `WorkerPresence`
as before (the owner through `session_owner`, the link looked at), derives the state with `Reading.derive` on that
presence with `exists: true` (the target resolved already, and a delete mid-way, its JSON gone under the deleting
lock, must read `deleting`, not `absent`; no `ContinueIntent` read), and `#busy_cell` takes `ALLOWED[:sched_chain]`
or `[:sched_same]` for it. Two op-local overrides keep today's order, each named by its `KNOWN_DIFFERENCES` entries: the
stop marker before the owner (any cell but `deleting` becomes `stopped`: F1, and an unknown owner's stop), and chain
mode's starting check with no one-turn-run check (a fresh starting marker without a worker's lock makes `go`
`worker_busy`: F1b). A skip cell's words are `BUSY_WORDS` (`worker_newer` is Skew's own). On `go`, a live worker
is asked through its Bridge (`#live_busy_reason`: `/activity`, an old chi, the three activity signals, the saved question, chain mode's
open streams) and any other session goes to the file checks (`#file_busy_reason`): those stay op-local, as restart's
SIGSTOP, features and Bridge reply do. The other deciders don't read `ALLOWED` yet.

## Characterization matrix

`spec/session_lifecycle/matrix_spec.rb` (rows, files and drivers in `spec/support/lifecycle_matrix.rb`) writes every
combination as real files: owner/link pairs (none, stale sidecar, tui, tui with a stale sidecar, deleting, a worker
Live, Starting, stuck, Leaving, Skew, an owner of unknown kind) × stop × starting × archived, one absent session, a
continue in flight on each archived no-owner row, and a start marked after the stop on each no-owner row with both
(the order is a row fact: `StartingMarker.claim` takes over only a start at or before `stopped_at`), and four rows
(idle, archived, stopped, a live worker's) with the transition lock held for real by another thread
(`transitioning`): their deliveries go through the seats (`InboxDelivery.deliver`, `deliver_turn`) and must answer
`TRANSITIONING`'s busy for a `:shared` row, the state's cell for a `:none` one. The owner lock's
holder, `ContinueIntent.in_flight`, `Process.spawn`, TERM/CONT, the Bridge and the restart fallback are stubbed; no
process starts. Each row checks that `SessionLifecycle.read` names the state its facts derive, then drives every
operation (one driver each, every private reach in that one file) and projects its answer into a cell. A row the
code can't make (a one-turn run's lock with a stop) is marked `reachable: false` with its note and still asserted.

Every answer must equal `ALLOWED[op][state]` (for the session hub, `SHOWN[state]`: `Web::SessionSummary.build`'s
status and bridge_up, the live its summary gates the open question on (`SessionSummary.shown`)), or be named by exactly one `KNOWN_DIFFERENCES` entry (op, a `when`
over the row, a plain reason); an entry that names no mismatch fails as stale. The entries are the findings for the
owner, not fixed: stop-first schedule checks under a one-turn run's or an unknown owner's lock (`#busy_cell`'s stop override), and attach's under a
one-turn run's, a deleter's or an unknown owner's; chain mode's starting check before any one-turn-run check (`#busy_cell`'s F1b override); a start
marked after the stop holding a resume off;
`wake_for_report` reporting a worker's `:live` as `:owned`. (Restart
never reading the stop, the restart and schedule reading a deleter as starting, the schedule's Skew words,
`busy_reason`'s live branch falling through to the starting check, and the hub's bridge_up, live and status overlay (F3/(c))
were fixed: their entries went stale and were removed.) The delivery columns are
generated from `WakePolicy::ROWS`, so for deliveries the matrix proves the states are drawn right (decide is a function
of the state), not what WakePolicy does; the literal columns and `SHOWN` are goldens.

## Locks and crash repair

`owner.lock` is the single-owner boundary for an Engine; its flock is released by process death. A starting claim uses
an atomic link rather than a long-held lock. A continue holds its exclusive `continue.lock` (and its new link's) from after the recap to the end;
a user's delete holds them exclusively for its whole run, and the prune, the retention sweep and a leaving worker's
delete for each removal ("Deletes, the prune and retention"); a stop holds it exclusively for its mark and TERM, an
archive for its task stop and markers, and a ring's wake shared across its check and resume ("Stops, archives and
the ring wake"); shared holds protect every `:shared` arrival (the seats, "Arrivals declare their hold"). Every delete takes its transition locks before the `owner.lock` deletion locks. Inside a worker, the lock order is Engine event lock, then
`WorkerExitClaim`'s mutex. Session saves serialize through their per-session save lock, and across Session objects
of one session in a process through `SessionMessages.locked` (per path). These locks protect separate
facts; there is no global lifecycle lock or atomic snapshot across all markers.

A split session's messages file (docs/sessions.md, Messages file) repairs itself on its owner's next save: a torn or
uncommitted tail past the committed bytes is cut by the next append, a generation no `<id>.json` names (a crashed
rewrite's, a replaced one) is removed once older than `STRAY_GRACE` — by a later save, or by the lazy retention
sweep's pass over every session dir, for a session never saved again (an idle link, an archived chain) — and a first
save's generation with no `<id>.json` is an orphan folder the retention sweep prunes. A generation shorter than its
committed bytes (a save syncs the generation before `<id>.json` names it, so only a lost sync, or a hand edit, leaves
one) fails closed as a corrupt file; a listing (`Generation#check`, a stat) shows it as a broken row
(`Session#damaged`), which a delete and retention take like any other; the owner, if running, writes its
messages into a new one.

A worker that crashes exits 1 and is not respawned just because input is queued. A message it had claimed whose turn
hadn't begun goes back to `input/` first, once (`SessionInbox.put_back`). A later delivery may start a new
worker; under its owner lock, startup settles a turn checkpoint and stale running status rather than replaying the
dead turn. Interrupted continue intents are repaired separately by session listing/the web hub, by a schedule tick with
something due, or before another continue (`SessionContinue.repair_interrupted`), not by worker startup. A pass tries each intent's lock before it
reads anything: held (a continue runs), the intent is left unread; taken, it loads that one session and lists the
fleet only for an older intent's descendants (no `archived_ids`), once per pass. A non-system error in the undo (bad
data) sets the intent aside as `continue.json.bad` with `continue_repair_failed`, as a corrupt intent.

A `SystemCallError` in one intent's repair (the undo's marker write on a full disk or an unwritable folder, a read
refused, the lock file's open, the set-aside's rename) is never raised from `repair_interrupted`: the intent stays,
the pass goes on with the next one, and `ContinueRepairBackoff` (`continue_repair_backoff.rb`) leaves that intent alone, unread, for 60 s
after the first failure, doubling to 600 s. It lives in the process's memory, keyed by the intent's path (a CLI run
starts fresh; chi web's hub, a pass every 10 s, stops retrying at each); `continue_repair_deferred` (sid, error, msg, retry_in) is a
WARN once per intent and error class, DEBUG while it repeats, and a success or the intent gone forgets it. A continue
of a session whose own intent is still there under the lock is refused (`SessionContinue::Refused`, `:undo_pending`:
"an earlier continue of X hasn't been undone yet (Errno::ENOSPC); try again in a minute"), so the crashed continue's
`archived_ids` are never overwritten.

### The transition lock (`SessionTransition`)

`continue.lock` is a session's transition lock, and `SessionTransition` (`session_transition.rb`) is the only code
in lib that flocks or probes it (`spec/session_transition_lock_spec.rb`). The file keeps its name: an older chi's
continue, followed send and delete honour it.

- `exclusive(ids, kind:, state_dir:, deadline:, refuse_transitions: false)` takes each id's lock in sorted order,
  creating a missing folder; `deadline: nil` blocks (no caller since the continue took a deadline), seconds retry
  until then (`0`: one try) and raise `SessionTransition::Busy`, which owns its refusal text and names the id. With
  `refuse_transitions` (a stop's; a deadline required, else `ArgumentError`) each failed try reads the holder again
  (`Busy.held(id, taker: kind)`) and raises at once when it is a transition (`Busy#transition?`: a delete, an
  archive, a continue whose intent names its new link); a stop, a repair, a holder that names nothing (an older
  chi's, a continue before its intent, the new link's own hold) and every shared hold are waited out to the
  deadline. Re-reading each try catches a delete that takes the lock while the stop waits behind a send. Ids taken
  before a busy one are let go. While it holds a lock it writes its `kind` into the file (cleared on release, never from a lock another
  holds; `try_exclusive` too).
- `holder(id, state_dir:)` is that kind (`:continue`, `:delete`), read only behind a failed shared try: a shared
  holder (a send), an older chi's continue, a raw flock and a crash's leftover name none. `Busy.held(id, state_dir:)`
  is the one place that says who holds a lock: a delete is "being deleted" whatever else is on disk; else a continue
  in flight (`ContinueIntent.in_flight`) is "being continued as <new id>" (`SessionChain::Continued`'s words), a
  continue before its intent "being continued", anything else "busy with another change" (each "; try again in a
  moment"). A stop is "being stopped", an archive "being archived" and a storage migration "being migrated" (not in
  `Busy::TRANSITIONS`: a stop waits it out, it is one session's conversion), said as a delete is: a non-continue holder
  (`other_than_continue?`) names no new link, and `in_flight` reads no continue under it, whatever intent a crashed
  continue left. `exclusive`'s own Busy, the seats' busy refusal (`deliver_turn`), the continue's `transition_busy`
  (its detail, which `--remote` reads back), `ContextChange.under`, `Participants.invite`, the delete's refusal
  (`DeleteRefused.held`), the delete preview and `SessionChain::Sharing` (below) take their words from it; a delete
  holding the lock makes the seats name no successor (`Hold.under`). The peer say/pair and the context push answer a status, `:busy`, whose words
  are the plain ones. Those are `Busy#retry_message`, `#message` for every taker but a stop: a stop's Busy
  (`taker: :stop`) that met a transition says what to do instead ("session ab12cd34 is being deleted", "… being
  archived", "… being continued as <new id>: stop that one"). `DeleteRefused.held` and `ArchiveRefused.held` keep
  the retry words (`retry_message`) for a stop they wrap.
- `try_exclusive(id, …)` is one try that creates no folder, crash repair's (`repair_intent`): a lock this thread
  holds counts as taken, so a repair reached inside a continue never undoes it.
- `shared(id, state_dir:)` is a non-blocking shared hold (an invalid id is `false`; the lock file is created, the
  folder only for a session whose file is there: a deleted session's folder is never made again, nothing is held and
  the caller's own gone refusal follows; a lock file it made for a session gone by the block's end is taken back),
  around every arrival's check and write (the seats, below), a peer say's, a peer pair's and a context push's
  continued check and write (`SessionAccess::Local#moved_on`), a context add or remove (`ContextChange.under`),
  and an invite (`Participants.invite`). A caller that can't write the session folder
  (a peer's chi behind the mailbox door) holds an existing lock file read-only, and holds nothing when there is none
  (no transition holds a file that isn't there; one starting after it is not held off).
- `SessionChain::Sharing.under(id, state_dir:)` (`session_chain/sharing.rb`) is `shared` with the one answer for a
  hold that failed: nil when the hold was taken (this thread's own exclusive hold too; an id that is no session id
  fails closed, `Held` with Busy's plain words, as `shared` yields false), else, from one `Busy.held` read, a continue's new link in flight
  (`Moved`, kind `:continue`: never under a delete, a stop or an archive, whatever a crashed continue left), else a
  saved successor under any kind (`Moved` with the holder's kind; `Successor.of` without the anchor: one
  `Session.list`, only on that refusal), else `Held` with the holder's kind. Both carry the holder's `Busy`
  (`Held#refusal` is it; `Moved#refusal` is `SessionChain::Continued`); callers add their tail and decide whether to
  name a non-continue `Moved`: the seats (`Hold.under`) and a context add or remove (`ContextChange.under`: "; try
  again in a moment" for a new link in flight, ": change it there" for a saved one) name nobody under a delete, a
  stop or an archive, on purpose, the peer say/pair, the context push and an invite (`Participants.invite`: ": invite
  there", "in a moment" in flight) name the saved successor. Every site that takes the lock shared across a check and a write uses it.
- `held?(id, state_dir:)` is a kernel probe (`in_flight`, `SessionChain::Delete::Preview`, `holder`): it creates nothing and ignores the
  registry, so it answers the same inside this thread's own hold.
- `forget(id, state_dir:)` takes back the lock file `exclusive` left for a session with no session file (one try
  EX|NB; held, or this thread's, it stays) and its folder when that empties it.

**Order:** transition locks (several ids sorted) before any `owner.lock`. A taker that holds an `owner.lock` (a worker:
a delegate follow-up, an ask, a plugin's send, a ring, its own objectives note) only ever takes a transition lock
non-blocking: shared, or, for a stop of its delegates (`HoldStop#stop_delegates`, `Plugin::Sessions#stop`:
`stop_session(lock_wait: 0)`), exclusive in one try; so no owner-then-transition path waits. **Token per thread:** an exclusive hold is
the current thread's (`Thread#thread_variable_*`, not per process: chi web is multi-threaded, and not fiber-local);
that thread passes through `exclusive` and `shared` of a held id without touching the file (a second flock on the
held descriptor, or a dup, would convert it). Work handed to another thread doesn't carry the hold: it takes it again
or is refused. Before the registry, a shared hold inside a continue's own lock was refused; nothing a continue runs
under its lock takes one of its own id or reaches `follow_guard`, `Delete.link` or `Delete.chain`
(`spec/session_continue_spec.rb` records any), but the undo's ring wake (`wake_for_rings` → `wake_for_report`), whose
shared hold passes through on the token by design. **No fork while held:** a forked child keeps the flock; workers
start through `Process.spawn`, whose descriptors are close-on-exec.

**A continue's hold** (`SessionContinue.run` → `continue_once`, `spec/session_continue_spec.rb` "the transition
lock"). Unlocked: the refusals known before anything changes (`check!`, `archivable!`) and the recap wait (up to
`RECAP_WAIT` 30 s), so a send during the wait goes in (the archive then refuses it as before) and a delete may take the
link (its exclusive hold then makes the continue's wait for the lock end busy, "being deleted"). Then one `exclusive([previous, reserved successor id])`, sorted, `LOCK_WAIT` (10 s) a try: under it the previous
link is loaded and `check!`ed again (continued meanwhile → `Refused :continued`; deleted → not found; the delegate
plan made again), then the intent, the archive (`archive_session` → `stop_session`, nested), the new link's spawn and
carry (notes, peers, context, objectives, `ChildMove` notes and rings), or the undo (`return_rings`,
`NoteMove.give_back`, unarchive, `wake_for_rings` → `wake_for_report` → `resume_session`, `discard_failed_link`'s
stop and delete of the new link). All of it runs on the continue's thread under its token: a shared hold or a nested
exclusive of either id passes through, so no step refuses itself (`exclusive` skips held ids). Busy: a plain id is
refused `:transition_busy` (`SessionTransition::Busy.held`'s words naming the holder, a 409 of that name from chi
web; a schedule's chain firing counts it a skip, `Schedules::SKIP_REASONS`); a `last:<id>` continue with tries left
resolves again and waits again, so a second firing of the same chain follows the first one's new link. Its check before the recap (`archivable!`) may find that link's worker starting (`StartingMarker`, fresh until
the worker holds the session): a `last:<id>` continue, on every try, the last too (`wait_start`), polls the marker
(`START_POLL`) for up to the try's `lock_wait` (capped at `StartingMarker::STALE`), checks again and gives the lock what
is left (`archivable_after_start`); past it the `:starting` refusal stands. A plain id is refused at once. Any sender's turn
that meets the hold is refused naming the successor from the intent (`follow_guard`, "Arrivals declare their hold"
below: `SessionChain::Sharing`), else `transition_busy`; so are a peer say, a peer pair, a context push into the
link's own source (`:continued` with `in_flight`, its new link saved or not), a context add or remove and an invite,
or `:busy` in `SessionTransition::Busy`'s words when the holder names none. Who
continues a link is one answer, `SessionChain::Successor.of(id, state_dir:, in_flight:)` (`via` `:next`, `:anchor`
or `:in_flight`), and the refusal one wording, `SessionChain::Continued` ("session X was continued as Y", "is being
continued as" in flight), each site adding only what to do next. The new link's worker starts inside the hold, in its own process: its boot writes into its
own session (`ChildMove.adopt`, `NoteMove.adoption`, its objectives notes) take no transition hold, and must not (they
would be refused by the continue's exclusive). The reserved folder (`exclusive` makes it) goes whatever way a continue
ends before the new link is saved, with any note left there given back to the previous link; crash repair drops a
crashed continue's the same way. `Schedules::FIRING_TIMEOUT` (70 s) covers the recap, a lock wait per try and the
archive.

### Deletes, the prune and retention

- **A user's delete** (`SessionChain::Delete.link` / `.chain`, from `delete_session` with the chain keywords and
  `delete_chain`: the CLI, chi web, `/exit --delete`) takes `exclusive(ids, kind: :delete, deadline:)` of every
  session it takes or brings back (a link: it, the previous link it would revive, its delegates that go; a chain:
  every link and their delegates), only ids still on disk (a gone one's folder is never made again), sorted, within
  `LOCK_WAIT` (10 s) from the start. The plan is made (a chain's checks run) again under them; ids it adds then (late)
  are a nested `exclusive` with the time left (held ids pass through). The stop (`release_for_delete!` →
  `stop_session`), the task stop, the owner locks (`locked`, kind deleting), the removal, the undo
  (`undo_deleted_link`) and the revival all run under the token. A lock not taken in time is
  `DeleteRefused.held(busy)`: `:continuing` when a continue holds it, else `:transition_held` (chi web's 409 of that
  name, which `--remote` reads back as `DeleteRefused`), Busy's words either way. A continue holding one of the ids
  when the delete looks refuses it at once (`:continuing`, no wait: its end would change what the delete takes), and a
  link continued while the delete waited for the locks is refused `:continuing` naming the new link rather than
  deleted as a middle link. `refuse_continuing:` no longer
  changes anything inside: either keyword takes `Delete.link`, which always refuses a held lock.
- **The schedule prune** (`Schedules::PrunePart`) takes `exclusive([link, next link], kind: :delete, deadline: 0)` per
  link, oldest first, and checks the link's hold (`prune_hold`: archived, a protector, a worker, an open descendant)
  before and again under it. Busy or a hold stops the prune below the link: never skipped past. The entry records it
  (`extra["prune_waiting"]`, `PrunePart.waiting`; `chi schedule list`/`show`), the log says `prune_waiting` once per
  link, and every tick tries a waiting entry again (`prunes_due`). The deletes inside are plain (`delete_ids`).
- **The retention sweep** (`SessionRetention.apply`, `prune_orphan_dirs`) and **a leaving worker's delete**
  (`WorkerBoot#discard_left_session`, `#delete_left_scratch`, after the worker let go of its owner lock) take
  `exclusive([id], kind: :delete, deadline: 0)` around the removal: held → kept (the sweep's `kept`; the worker's
  `kept_session` / `scratch_kept`), and a later sweep takes it.
- The automatic deletes inside a transition (a continue's `discard_failed_link`) and `delete_resolved` /
  `remove_files` themselves take no transition lock: the callers above hold it, so a continue's undo never refuses
  itself.

### Stops, archives and the ring wake

- **A stop** (`SessionManager.stop_session`) takes `exclusive([id], kind: :stop, deadline: lock_wait,
  refuse_transitions: true)` (`STOP_LOCK_WAIT` 10 s for a short hold; a continue naming its new link, a delete or an
  archive refused at once) for the stop marker, the reminders hand-off, the turn cancel (after the marker, so the worker starts no message queued behind it), the owner read and the
  TERM/CONT; the owner wait after it (`wait:`) runs unheld. The turn cancel (a Bridge call whose read timeout is
  `STOP_CANCEL_WAIT`, then up to `STOP_CANCEL_WAIT` for the worker's save) is the one deliberate, bounded exception
  to "never a Bridge wait under a hold": a refused stop leaves the turn running, and no deadlock follows, because
  every shared taker refuses at once on a held lock, a worker's own exclusive takes are one try, and the canceled
  worker saves its turn without the transition lock. Only
  a saved session's lock is taken (a gone one's folder is never made again; `Session.mark_stopped`'s not found
  follows). A hold this thread has passes through: a continue's archive (`archive_session` → `stop_session`), its
  `discard_failed_link`, a delete's `release_for_delete!`; a plain delete with a stop (no chain keywords, a scratch's
  end: `delete_resolved` takes no transition lock) turns a held one into its own refusal (`stop_held` →
  `DeleteRefused.held`). Not taken in time, or held by a transition → `SessionTransition::Busy` (`taker: :stop`),
  nothing canceled or marked: chi web's 409 `stop_held` (`kind`, `successor_id`: `--remote` builds the same Busy), `chi sessions
  stop` prints it and exits 1. A worker stopping its delegates (the exit ask's stop-all, a plugin's
  `ctx.sessions.stop`) tries once (`lock_wait: 0`): it holds its own `owner.lock`; a held child is left running
  (logged / the plugin's `Error`, Busy's words).
- **An archive** (`archive_session`) stops the tree's live workers first (each stop its own hold, as above), then
  takes `exclusive(tree on disk, kind: :archive, deadline: ARCHIVE_LOCK_WAIT)` (10 s) for the background-task stop
  and the archived markers; a delegate its stopping worker discarded gets no folder again. Inside a continue the
  previous link passes through and its delegates are taken. A lock not taken in time, its own or a stop's, is
  `ArchiveRefused.held` (`:transition_held`, Busy's words; chi web's 409 `busy` with that reason, `--remote` keeps the
  words). Its checks (`archivable!`) come before any lock, as before.
- **A ring's wake** (`wake_for_report`: `InboxDelivery.wake(:ring, hold: :shared)`, on the resolved link) holds the
  lock shared across the decide and the resume, so a stop lands before the check or after the start (its marker then
  stays and the new worker exits on it, or the TERM reaches it): never between them. A transition holding it now →
  `:busy` (`:continued` with a continue's new link), the ring left on disk. The ring's own write and its first wake
  (`ChildReports.ring` → `InboxDelivery.deliver(:ring)`, a `:none` row, its start on another thread) hold none:
  still open (Open windows).
- **A restart** stays outside the lock (D3): it spans two processes (the old worker's leave, the new one's spawn).
  Open windows has its row.

### Arrivals declare their hold

Every `InboxDelivery::WakePolicy::ROWS` row names `hold:` (a required keyword: a row without it doesn't load), pinned
by `spec/session_lifecycle/allowed_spec.rb`. The hold is taken once, in the three seats, by `InboxDelivery::Hold.under`:
`Dispatch.deliver` (around the refusal check, the write and the wake), `Dispatch.wake` (around the wake) and
`SessionManager.deliver_turn` (`follow_guard`, around all of the delivery: the resume, the Bridge's wait and post, the
file and the second liveness check). Not in `resume_session` / `start_for_inbox`: a continue's undo reaches them on its
own token. A seat met by a held lock refuses, nothing written: a continue naming its new link, else a saved successor
(`SessionChain::Sharing`'s `Moved`, but never under a delete, a stop or an archive) → `:continued` / 409
`link_continued` with `successor_id`; else `:busy` / 409 `transition_busy`
(`DeliverResult::BUSY`, `SessionTransition::Busy`'s words). chi send, an ask and the Exchange under them retry busy as
they follow a continue (`Exchange#relocate busy:`: the same link again, within `CONTINUING_WAIT`); a same-mode schedule
firing counts it a skip; the web composer, a delegate follow-up, a plugin's send and a participant's turn report it.

| Row / arrival | Hold | Why |
|---|---|---|
| send, push, peer, schedule, plugin, delegate, participant, agent, automatic | `:shared` | A turn or a push landing in a link being continued would be un-archived beside the new link or never read. |
| note (chi note, `send_note`, a broadcast, objectives) | `:none` | `NoteMove` moves a note written during a continue, the new link adopts one after (`NoteMove.adoption`), a failed continue gives them back; the new link's boot writes its own inside the continue's hold. |
| ring | `:none` | `ChildReports` rings once, no retry; `ChildMove` moves rings (`return_rings` gives them back); a continue's undo wakes for them on its own token. |
| fresh_verdict | `:none` | `VerifyFresh.forward` writes once, no retry; the verdict is for the card in the parent it names, continued or not; it starts no worker. |
| leave (respawn) | `:none` | After the worker's own release, spanning two processes (outside the lock); a refusal would drop a restart or queued input's start with no retry; a continue stops the worker first and the stop wins. |
| context add / remove (`Local#context_add`/`#context_remove`, chi web's URL add and detach) | shared | `ContextChange.under` (`SessionChain::Sharing`): a continue copies the session's own sources. Refused `ContextSources::Held` (423 `context_busy`), naming who continues the session as the seats do, else Busy's words. |
| context push, peer say, peer pair | shared | `SessionChain::Sharing.under` (`Local#moved_on`): `:continued` naming a continue's new link in flight, else a saved successor whatever the holder; else `:busy`. The say's delivery seat holds again (shared beside shared). |
| invite (`Participants.invite`) | shared | `SessionChain::Sharing.under`: a continue archives the link and ends its grants; refused `Grants::Invalid` naming who continues the session (any holder), else Busy's words. |
| revoke, peer unpair | none | Removals: a continue ends every grant at the archive, and an unpair of a continued id ends the live link's pairing too (`Local#peer_unpair`); refusing them would only make the owner retry. |
| `Local#answer` / `#dismiss`, cancel (cut), the attached TUI's `post_turn`, `Bridge::TurnRoutes#enqueue_turn` (the input fallback) | worker-side | Bridge-only: the live worker's own session (a continue's archive stops that worker and `archivable!` refuses it busy or queued). Over `--remote` the TUI's turn is chi web's turn route, `deliver_turn`'s seat. |
| The new link's boot (`ChildMove.adopt`, `NoteMove.adoption`, its objectives notes) | worker-side, none | Runs inside its creator's exclusive hold of the new link: a hold there would be refused until the continue ends. |
| A worker's note from plugins (`Engine#plugin_note`: a `/reload` switch, a switched-to version's first hook failure) | worker-side | The live worker's own session; one still waiting at a continue moves with the other notes (`NoteMove.move`). |

The raw `SessionInbox.write_*` sites are pinned with their hold in `spec/session_lifecycle_writers_spec.rb`. An older
chi's (0.190.x) worker or chi web takes no hold: its arrivals go in as before, and the tolerance paths stay
(`archivable!` refusing queued/busy, `NoteMove`, `ChildMove`'s movers).

## Open windows

These are documented race boundaries, not promises of an atomic lifecycle transition:

| Window | Code comment / current behavior | Pin |
|---|---|---|
| A ring wake decides to start, then a stop lands before resume (closed). | Before: `SpawnPart#wake_for_report` (`session_manager/spawn.rb`) checked, then `resume_session` cleared a stop that landed meanwhile and started the worker. Now the wake holds the session's transition lock shared across the check and the resume and the stop takes it exclusively for its mark and TERM: the stop comes after the start, whole (its marker stays), or the wake meets the stop's hold and leaves the ring on disk (`:busy`). | `spec/session_manager/spawn_spec.rb` ".wake_for_report" (a stop from another thread in the start callback is held off and its marker stays; a held lock answers `:busy`, nothing started). |
| A ring's own delivery wakes the parent while a stop lands. | `ChildReports.ring` → `InboxDelivery.deliver(:ring)` (a `:none` row: its write must never be refused) decides, then starts the parent on another thread (`ChildReports#starter`, `start_for_inbox`): the hold of `wake_for_report` does not cover it, so a stop between the decide and the start can be cleared by it as before. | No pin (declared); a shared hold around the start alone, on the starter's thread, would close it. |
| A restart outside the transition lock. | `restart_session` asks the worker to leave and its successor to start (or the fallback TERMs and resumes); it spans two processes, so it takes no transition lock (D3): a continue, a delete, a stop or an archive may interleave with it, each with its own checks (the restart precheck reads `SessionLifecycle`). | No pin (declared). |
| A stop's owner wait is unheld (its turn cancel: closed). | `stop_session` waits for the owner after it lets go of the lock: a send in that wait may go in (and a new worker start after the wait, as before). The turn cancel now runs under the stop's hold (its Bridge read bounded by `STOP_CANCEL_WAIT`), so a stop refused busy no longer ends the turn. | `spec/session_manager/lifecycle_spec.rb` "under the transition lock" (held for the mark and TERM, not the owner wait) and "mid-turn" (the cancel under the stop's hold, its read timeout; a refused stop cancels nothing). |
| Empty-session discard races a delivery (closed for turns and notes). | `WorkerBoot#discard_left_session` (`worker_boot.rb`) checks emptiness after releasing the worker lock and again under the deletion lock (`delete_session`'s `still:`): a send or note that went in before the lock keeps the session. One that reads the session during the lock is refused (`DeliverResult::DELETING`, a note as gone); one that read it before the lock and wrote after it reads it again after its write and takes its file back (`SessionInbox.withdraw`), so no turn or note is reported delivered and then removed. No new lock for that: the write-then-reread and the recheck under the existing deletion lock close it (the discard also tries the session's transition lock once, kind `delete`: a send or a transition holding it keeps the session). What remains: a ring or fresh verdict that read the session before the lock and wrote after it is not taken back: it goes with the directory, or stays for the next worker if the delete gives up; neither is reported to a person. | `run_session_loop_spec.rb`: a send at deletion-lock acquisition is refused; one just before the lock keeps the session. `delivery_spec.rb` / `note_delivery_spec.rb`: the lock (or the removal) between the check and the write, deterministic through the bridge / writer seam. |
| Stop reads an owner pid, then sends TERM. | `LifecyclePart#stop_session` (`session_manager/lifecycle.rb`): the pid can be reused between the owner read and `Process.kill`; protecting that requires a real pid-reuse scenario. | No unit pin: pid reuse/process signaling is not reliably representable without real processes. |
| Saved `status` is used as a lifecycle hint. | `LifecyclePart#restart_fallback_holds` and `RemovalPart#archive_refusal` (`session_manager/lifecycle.rb`, `session_manager/removal.rb`) use saved `running` status as a busy hint; status is not a lock or proof that a worker is alive. | Unit spec: pin fallback refusal from saved status without a live Bridge. |
| Stop/start ordering depends on wall-clock `at`. | `SpawnPart#claim_start` and `StartingMarker#claim` (`session_manager/spawn.rb`, `starting_marker.rb`) compare `starting.at` with `Session.stopped_at`; same-time starts are treated as before the stop. Clock adjustments across processes are not serialized. | Unit spec: pin the inclusive `at <= over_before` takeover boundary. |
| A delete stops a session's background tasks. | `RemovalPart#remove_session_files` (`session_manager/removal.rb`): with `running_tasks:` a stop, `RunningTasks.stop!` runs under the DELETING owner lock, after the `StartingMarker.fresh?` re-check and `still`, for up to ~4 s; meanwhile a send, a schedule or a resume is refused as deleting. With `REFUSE` the same seat lists the final file again and refuses a task started since the op's check (`worker_stopped` set when the op stopped the worker; `stopped_worker` names whose). `SessionChain::Delete` lists a whole batch (a link and its D7 delegates) once under the batch's locks, before any of it goes (`refuse_tasks!`), and its removals then skip the per-id re-check (`RunningTasks.after_check`), so no refusal comes after part of the batch went. A chain with `--stop-tasks` stops link by link inside each `locked(batch)`, serially: up to ~4.5 s per link, N links N times that, with that batch's locks held; a link refused part-way keeps its tasks running. A stop that outlives the join's deadline (`unconfirmed`) is reported as not stopped and may still finish after the files are gone (its thread goes on writing the record under the session's working directory, not the session dir). | `removal_spec.rb` (a worker's `OwnerLock.acquire` during the stop fails; the re-check refuses a new task), `session_chain/delete_spec.rb` (link by link, part-way; a task started after the up-front check keeps the link, its delegate and the chain whole). |
| An archive stops a session's background tasks without a lock (closed for transitions and sends). | `RemovalPart#archive_session`: the stop runs after the tree's workers were stopped and waited for (`stop_session(wait:)`), before the marker; a worker that outlives the wait records the stop itself from the `stop_requested_by` flag on disk (`record_exit_status` / `correct_finished_record`). The task stop and the markers now run under the tree's transition locks (kind `archive`): a send, a continue or a delete doesn't interleave with them. Still open: a task started after the listing isn't stopped (archive refuses `busy` up front), and a send between the workers' stop and the archive's hold goes in (the archive then hides it, as before). | `removal_spec.rb` (the stop sees no owner left); `session_archive_spec.rb` "under the transition locks" (held as an archive for the markers, Busy → `transition_held`). |
| A peer say, peer pair or context push during a continue (closed, N1). | Before: `Local#peer_say` checked `continued_as` (archived with a saved successor) and posted through `InboxDelivery.deliver(:peer)`, a pinned row that skips Head's in-flight look and `follow_guard`; between the archive and the new link's save a say went into the old mailbox after `PeerContinue` had read it, and was never read (its line said "it reads this if you reopen it"). Now each takes `SessionTransition.shared` across the continued check and the write (`Local#moved_on`), never across the Bridge feature probe or the receipt wait: a continue holding the lock refuses it `:continued` naming its new link (in flight), else `:busy`. A say that holds the lock first goes in and the continue's carry takes it. | `session_access_local_spec.rb` "while a transition holds the session's lock" (say, pair, push refused naming the successor, Busy without one, mailbox and source unchanged); `session_continue_spec.rb` "refuses a peer say during the transition" (a real continue, the say made between its archive and the new link's save). |
| A send between a continue's exclusive hold and its archive marker (closed). | Before: `follow_guard` held only for a followed send to an archived link, so a send (any sender) to a link a continue held but had not archived yet went in, and the archive then refused the continue as busy or queued. Now every `:shared` row's delivery takes the hold in its seat: refused naming the new link (`link_continued`), else `transition_busy`. | `spec/session_inbox/hold_spec.rb` (each sender busy under a really held lock; a send to a link not archived yet refused naming the new link); the matrix's transitioning rows. |
| A frozen worker's Bridge post under a send's hold. | `deliver_turn` holds the session's lock shared across the Bridge's post (up to `BridgeClient::READ_TIMEOUT` 30 s for a worker that doesn't answer); a continue of that session waits `LOCK_WAIT` per try and is refused `transition_busy`, and a stop or an archive waits its 10 s and is refused (`stop_held` / `transition_held`, "busy with another change"): stopping that frozen worker can take a second try. | No unit pin: a frozen worker's post is a timing case. |
| A delete or a send during a continue's recap. | `SessionContinue.continue_once` waits for the recap before it takes the transition lock: in that window a link delete and the delete preview no longer see a continue (`:continuing`): the delete may take the link's lock exclusively, and the continue's lock wait then ends busy ("being deleted"); a followed send to the link goes in. Under the lock the continue checks the link again: deleted → not found (its folder not brought back), continued by another → `Refused :continued`, a turn queued → the archive's refusal. | `session_continue_spec.rb` "the transition lock": the lock not held during the recap, a send then accepted, a link deleted or continued during the recap refused under the lock. |
| A stop is refused during a live continue. | `ContinueIntent#write` records the new link before archive; if the live continue names it, a stop refusal can name that successor up to a few seconds before it is saved while the archive waits up to 5 s and then spawns it. Opening the named link at once can show gone until it appears, and a failed spawn means it never appears. | `continue_intent.rb` (`in_flight`) and `session_continue.rb`. |
| The new link's worker boots inside the continue's hold. | `SessionContinue.spawn_continuation` spawns it while the continue holds the new link's transition lock exclusively; its boot writes (`Worker#start` → `ChildMove.adopt`, `WorkerInbound` → `NoteMove.adoption`, its objectives notes through the note row, `:none`) take no transition hold. A hold added on that path would be refused until the continue ends (drop the new link's hold before the spawn instead). A send or a peer pair to the new link from outside is `transition_busy` until the continue lets go (milliseconds after the spawn): the senders retry. | `session_continue_spec.rb`: the boot's adoption on another thread makes no `SessionTransition` call, adopts the note, and a note through `NoteDelivery` goes in. |
| An unpair or a revoke during a continue. | `:none` (above): the continue archives the old link, saves the new one, then copies the pairing in the new link's `before_spawn` (`PeerMailbox.carry_links`, reading `link.json` at that moment, so an unpair before it wins). An unpair that lands between the copy's read of the old `link.json` and its write of the new one removes the old link's only; the copy keeps the peer paired with the new link (unpair again). | No pin (declared). |
| Sends to a session a delete holds (open, by design). | `SessionChain::Delete` holds the transition locks from before its stop to the end: a send, a push, a peer say or a context change to the link, its previous link or a delegate that goes is refused `transition_busy` "being deleted" for the stop (up to the delete's wait, 10 s from the CLI), the task stop (about 4 s a link) and the removal; a chain delete holds every link's for the whole chain (N links × stop + tasks: minutes for a long chain with `--stop-tasks`). chi send and an ask retry within their wait; the web composer, a delegate, a plugin and a participant report it. Before, those sends went in and the delete stopped or removed them. | `session_chain/delete_spec.rb` "under the transition locks" (a send during the stop refused as being deleted, both locks the delete's). |
| A delete meets a send's or another change's hold (closed). | Before: `Delete.link`, `hold_all` took `SH\|NB`, so a continue was refused but another delete, a prune or the retention sweep could run beside it, and a send held nothing off. Now a user's delete waits up to `LOCK_WAIT` for the locks exclusively, then refuses (`continuing` / `transition_held`, the holder named); the prune, the sweep and a leaving worker's delete try once and keep the session. | `session_chain/delete_spec.rb` (a short shared hold waited out, a long one refused, a held delegate refuses), `session_retention_spec.rb`, `session_discardable_spec.rb` (held → kept). |
| A prune at a link it can't delete (closed: visible, never skipped). | Before: a link another enabled schedule protects (its anchor inside the chain, a stale head) was refused `prune_stopped` at every firing, after the link's delegates were already deleted, and the chain grew silently. Now the hold is checked before anything in the subtree goes and the prune stops there with a record (`prune_waiting`, list/show) and one log line; a held transition lock on the link or the next does the same, and every tick retries. Still open: the chain grows behind such a link until the other schedule is cancelled (re-linking the chain around it is held, D6). | `schedules_spec.rb` "a prune held at a link" (held link: kept with every later link, resumed next tick; next link held; the mid-chain schedule: one log, list/show lines, nothing deleted around it, gone after cancel). |
| A request reaches a worker whose crash, signal or stop teardown is shutting its Engine (closed). | Before: `Worker#teardown` ran `Engine#shutdown` with the Bridge's intake still open and marked the lock leaving after it: a held or anytime `POST /command` meanwhile started a thread the shutdown's join had already missed (cut at the process exit), a loop command queued after `drop_queued_commands` never got its `command_ran`, and the leave paths closed the port before marking the lock (a client read Live and met a refused connection). Now every way out marks the lock leaving, then closes the intake, with the event log held (`close_intake_leaving`), before the queued commands are dropped and the Engine shuts down; the Bridge stops last. A raise in `start` or `serve` (outside the teardown) is not covered. Two effects of the closed intake during the shutdown's join: an anytime command waiting on a confirm card can no longer be answered (it ends at the join's deadline), and participant audiences go not-live (`Bridge#stopped?`), as on the leave paths; open streams still carry `command_ran` and cancelled cards. | `spec/worker_spec.rb` "is closed, the lock marked leaving, when the Engine's shutdown starts" (signal, crashed, stopped), "marks the lock before it closes on an idle exit" (and on /exit, on a restart), "marks leaving and closes the intake under the event log before the Engine's shutdown, the Bridge last"; `spec/bridge_spec.rb` "closes its intake again after #stop without raising". |
| Several methods write or remove the same marker. | The definitions/callers in `session.rb`, `starting_marker.rb`, `archive_store.rb`, `bridge.rb`, and `reminder_carry.rb` are the source of truth; these APIs have multiple call sites. | `spec/session_lifecycle_writers_spec.rb` pins the call-site allow-lists; it does not claim their operations are one transaction. |

## Adding a transition

1. Name the fact being changed and its on-disk format; add cross-version handling to `SessionStores` when applicable.
2. Put the write/removal in its owning module and add the call site, with its reason, to
   `spec/session_lifecycle_writers_spec.rb`.
3. Identify every decider that reads the fact and how it observes the change (lock probe, direct read, poll, or SSE).
4. If the change touches an open window above, extend its pin in the corresponding unit spec; don't hide a race with a
   sleep or a process-wide integration test.
5. A new arrival (a `WakePolicy` row, a delivery outside the seats) declares its hold: `hold: :shared` (the seat
   takes it) or `hold: :none` with its reason; a raw `SessionInbox.write_*` site is listed with its hold in
   `spec/session_lifecycle_writers_spec.rb`; one outside the inbox that changes what a transition carries takes
   `SessionChain::Sharing.under` around its check and write (see "Arrivals declare their hold"), which answers who
   continues the session when a transition holds it.
6. If the fact changes a state, update `SessionLifecycle::STATES`/`Reading.derive` and `CANONICAL`, then the
   `ALLOWED` cells (the literal ones by hand; the delivery ones follow `WakePolicy::ROWS`) and the matrix's rows; a
   decider that answers otherwise is a `KNOWN_DIFFERENCES` entry with its reason, never a silent cell change.
7. A new multi-step transition takes `SessionTransition.exclusive` with its own `kind` (add its words to
   `Busy::WORDS` so `Busy.held` names it; any kind but `continue` names no new link; a long one a stop should not
   wait for goes in `Busy::TRANSITIONS`, and a stop meeting it is refused at once), with a deadline, before any
   `owner.lock`; an automatic one tries once (`deadline: 0`) and leaves the session for later, and so does one a
   worker runs (it holds an `owner.lock`). A literal operation that takes the lock gets its `TAKES_LOCK` cell.
8. Recheck lock order, crash cleanup, and the existing file-format/compatibility specs before changing runtime behavior.
   A transition that must exclude a continue or an arrival takes the transition lock through `SessionTransition`,
   never its own flock of `continue.lock`.
