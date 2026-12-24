# Session objectives

A session's objectives are a short list the user types: what this session is to achieve. The first version is a
try-out, so each piece can come out alone. There is no new message kind or store: the list is a note in the
conversation and the command writes a note file. Terminals show the default note bubble; the web draws it
([The page](#the-page)). For the user's side, see
[sessions.md](../sessions.md#objectives) and [cli.md](../cli.md).

## The object and the entry

`Objectives::List` holds `Objectives::Item`s (`id`, `text`, `status` active|done|dropped, optional `done_when`) and the
number the next id takes. That number only grows, so an id is never reused, not after a drop or a `set`. `done_when`
is a hint, never enforced.

Each edit is a whole new list in one note entry:

```ruby
ContextNote.message(note_id:, text: list.text, source: "objectives", header: ContextNote::OBJECTIVES_HEADER,
                    objectives: list.to_payload)
```

- `objectives` is one key in `ContextNote::KEYS`, so everything that copies a note field by field keeps it
  (`ChatLoop#plain`). A note is also what `take_initial_prompt` and `TurnFlow#restore` already handle, which is why
  this isn't a new kind.
- The payload is `{"next" => 3, "items" => [{"id", "text", "status", "done_when"}]}`, in string keys before a save and
  after one (`List#to_payload`). `Objectives.from_payload` reads either style.
- It is never sent. The wire gets role and content only, and the frame instructs by itself:

  ```
  [OBJECTIVES, set by the user. What the user wants this session to achieve; replaces any earlier list. Keep work on it. Say when something falls outside it. Don't change it yourself.]
  O1 [done] Two coffees, open the cart
  O2 Stops before checkout (done when: no order is placed)
  [END NOTE]
  ```

  A dropped item is left out of the text, and a list with nothing left says `(no objectives now)` so that it still
  replaces the one before it. The frame has no clock, and there are no system prompt lines about it, so a session with
  no list adds no note and no prompt line. It still carries the tool's bytes ([Moves](#moves)).

A note body isn't escaped when it is saved, and a system-role note reaches the model as it stands, so outside text
could carry a line that looks exactly like this frame. On the wire, `Steer.wire_text` leads such a line with `(quoted) `
(`Steer::FORGED_OBJECTIVES`). That covers every entry with a kind, on both loops: a context note, a peer's `send_note`,
`chi note`, a delegate report, a steer. A participant's message gets the wider `FORGED_OPENINGS`. The real note is
known by its `objectives` payload key, never by its text. The saved content stays raw, the rewrite is deterministic,
and text with no such line goes out byte for byte, so the prompt cache holds. The owner's typed prompt has no kind and
isn't touched. Tool output isn't covered: it goes out as a tool result, not as a system message.

A payload whose `next` isn't an Integer or whose `items` isn't an Array is not a list (`from_payload` answers nil), so
it can't wipe the fold or restart the ids.

## The current list

`Objectives.build(conversation, pending:)` is a pure fold over the entries, shaped like `WorkingSet.build`: the newest
list note wins, and a pending payload wins over that, because a file not yet absorbed is newer than anything in the
conversation. `Objectives.pending_payload(session_dir)` finds the newest objectives file among the notes;
`Objectives.current` is the two together.

`build` also fills `List#moves`, the latest `Objectives::Move` per id ([Moves](#moves)). Moves are never in the frame or
the payload, so an edit and a continue carry none: a new link starts with no last move.

## Editing

`/objectives` (`ObjectivesCommand`, registered `anytime`) reads `Objectives.current`. An edit goes out through
`NoteDelivery.deliver(objectives:, pin: true)`, which means:

- It stays in its own session, even one that was continued: the list is built from this conversation, so it never
  follows the chain to the newest link (as other notes do) and overwrites that link's list.

- One edit's read and write are one step (`Objectives.with_lock`, a file lock in the session's folder, across threads
  and processes), and the worker's absorb holds it from its claim to the files' delete, so no edit reads between them.
  Each note holds a whole list: without this, two edits that read the same list lost one.
- `done` refuses a dropped item, and `undo` puts an item back to active.
- A part with no text of its own refuses the line. An empty done-when is none, and of two done-when groups the last
  counts. A leading `[done]`, `[dropped]` or `[active]` is stripped, so a text can't pass for a status. Any whitespace
  collapses, Unicode line separators too, so each item stays one line of the frame.
- It never writes session.json and runs on any thread: it only adds a file to `notes/`.
- It is refused while a `--non-interactive` one-shot has the session, with the reason `chi note` gives
  (`NoteDelivery::ONE_SHOT_REFUSAL`, in `OwnerLock::TUI_BUSY`'s words).
- A second edit stacks on an unabsorbed first, since the current list reads the pending file.
- `WorkerInbound#absorb_notes` adds only the newest list in a batch and deletes the others, so edits made during a
  turn cost one entry. It runs between turns: an idle edit lands at the worker's next pass (the fallback tick, or just
  before the next turn), and a mid-turn edit waits for the turn's end. A long coordinator turn is the known gap.

The attached TUI and the web composer send the line like any session command (the registry's listing tells them it
runs mid-turn too). So does `chi send -m "/objectives …"`. A participant's command is refused as any other is.

## Moves

The `objectives` tool (`Tools::ObjectivesTool`, schema last in `TOOL_SCHEMAS`) has one action, `move`: `id`, `note`,
optional `evidence` and `state`. A call with no `action` is a move too. It is information only: nothing is written, and the call in
history is the record. A handler can't append an entry mid-turn safely, and a system entry would split a call from its
response, so there is no new entry kind. `Objectives.moves_in` reads the calls back with
`LLMContextStale.paired_runs`, as `WorkingSet` does: both hosts' forms, a `call_tool` of it as it ran. A run whose output
counts only if its output is the tool's answer that it recorded that id (`ObjectivesTool.recorded?`): a call with no list,
a refusal, a denial or an interrupt recorded nothing. A rollback that drops the turn drops its moves.

Mid-turn, `session.messages` doesn't hold the running turn. `/objectives` adds the loop's own conversation
(`Engine#live_conversation`, a `dup` read on the command's thread), because `Engine#plugin_messages`' running part (the
Bridge's `TurnAccumulator#current_messages`) leaves tool calls out. A move shows once its result is in.

- **State** (`ObjectivesTool::STATES`): where the objective stands in the agent's view, `progress` (the default),
  `blocked` or `done`, stripped and downcased (`state_of`); another word is refused with an `Error:` naming the three,
  nothing recorded. `done` is a claim, never a status change. `Move#state` is `progress` for a saved call with none or
  an unreadable one, so an older session's moves read as before. `Move#line` (the `/objectives` listing) leads with
  `claims done: ` or `blocked: `; the view's `move` carries `state`; Check this's request says "The agent claims this
  objective is done" for a done move. `ObjectivesCheck.mark_of` leaves the state out: `Move#ref` already makes a new
  call a new move, and a state in it would drop every saved verdict at the upgrade.
- **Backing** (`Objectives::Backing`, `objectives_backing.rb`): what the move's own turn ran before it, derived by the
  harness, since the model sees run ids only with the forget layer on and can't cite a run in general; its `evidence`
  stays free text. `moves_in` builds it from the same `paired_runs`: the runs after the nearest turn opening before the
  move's entry (`Speaker.turn_prompt?`, what bounds a turn's slice), up to the move, those before it in its own batch
  too. `edits` counts the edit and write runs that succeeded (not a failed, denied or interrupted one); `command` is the
  last finished `execute` or `task_wait` run's `ok` or `failed`, read on the text after `ToolActivity.saved_result_text`
  (with `tool_activity_status`, so a grep that found nothing is `ok`). No command: one the guardrails denied, stopped or
  interrupted, an execute handed over as a task (it still runs), a `task_wait` whose task hadn't finished (a timeout, a
  waiting message: its header's `status:` isn't `completed` or `failed`) or that waited on nothing.
  `edited_after_command`: an edit or write succeeded after the last command that ran after the turn's first successful
  edit (a command before any edit, `rg foo` → edit → done, checked none of the turn's edits, so an edit after it isn't
  stale). The one flag, `unbacked`, is only for a `done` move after a command ran: the last command failed, or an edit
  came after the last command that checked one (edit → rspec → edit → done). A `progress` or `blocked` move never flags,
  and neither does a turn with edits and no command (a docs change would flag every time) or one with neither: those
  are Check this's business. A result `paired_runs` can't pair is left out without a word, so there is no "unknown"
  value. A rollback that drops the turn drops its runs with its move. The forget layer changes what is sent, not the
  stored entries, so a forgotten run's status still reads. The view's `move` carries `backing` (`edits`, `command`,
  `edited_after_command`, `unbacked`); `/objectives` says `not backed: edited after the last command ran` or `not backed:
  the last command failed` under a flagged move, and nothing for any other.
- **The answer** says it recorded a move, that the list is unchanged and that the user edits it with `/objectives`; so
  does the schema's description. Other actions get an `Error:` with the same sentence. A small model told to edit the
  list has nothing to call, and this is the only place it is told so: no stable-prompt line.
- **No list**: `There are no objectives here…`, not an error, for a delegate (its fold is empty), a session with no list
  and a kernel without a session (`Tools::Peers#objectives` is nil; `Engine::PeerView#objectives` reads the session).
- **Refused**: an unknown id, a dropped objective, an empty note. A `done` objective takes a move.
- **Declared**: on `full` (`all_core`) and on the coordinator kit (its bundle adds it); named in the not-loaded line
  elsewhere, and so counted in `find_tools`' chi line, and among the deferred tools on a host that loads tools.
- **Cost**: one extra generation when the move is the step's only call, none when it comes in a batch with another call.
- **Guardrails**: no rule names it, so it passes with no ask, in `strict` too. `PairBoundary` denies it as owner-voiced: a move stays in the owner's history and reads as the
  session's own.
- **The row**: `recording a move` in the TUI's line with `id=`, `state=` (blocked or done only, before `note=` so a cut
  can't drop it: `ToolActivity#objectives_state_param`), `note=`, `evidence=`; the web's row is `objectives O2 note · evidence`
  (`ToolActivity#tool_title`, unchanged, so an open page of the previous release still reads it). The page reads the
  state from the row's params (`objectives_state.js stateOfParams`): a reload's row carries its saved params line
  (`MessageParts#tool_part`). No UI of its own.

`serves` on `ask_user_question` waits until moves read well. The model can't edit the list.

## Proposals

`action: propose` (`change` add, reword, done or drop; `id`; `text`; `note`, why) checks the change against the list
(`Objectives::Proposal#refusal`: its line through `Objectives::Edit`, the edit the card's Apply runs, so the tool refuses
what Apply would) and hands it to `Engine#propose_objective` (`TurnStages::Objectives#propose`), which keeps it until the turn is over,
as `TurnStages::ContextJudge`'s cards are kept. `run_turn`'s ensure (`Engine#show_objective_proposals`, the cards `TurnStages::Objectives#finally` gives) shows them only for a turn that completed: a canceled or
failed one drops them, so its Apply card never outlives a turn whose call a
rollback has taken out of the history, and nothing carries over to the next turn. A card is between turns (no
`in_turn`), so it writes no `pending_card.json`, the stage doesn't say it waits, and it keeps its buttons over a
restart (`CardStore` takes them only from a card shown in a turn). The same change twice in a turn is one card. A P3
finding stands: a card action can't carry a plain reply, so an action here is a real edit.

Apply is `/objectives --card ID done O2`: the proposal's own line (`Proposal#line`) behind a prefix the command reads
(`ObjectivesCommand::CARD`), so it goes through the one route, with its refusals. On success the card with that id is
replaced by a one-line notice. Dismiss (`--card ID dismiss`) only folds it. Either is recorded under the lock
(`objectives_cards.json` in the session's folder), so a repeat, from a stale tab or a second tap, applies nothing: it
says the proposal was already applied and folds the card again. A reword carries what it was proposed against
(`--was`, `Objectives.fingerprint`) and is refused when the item has changed since. It keeps the item's done-when unless its text
brings its own. The page keeps a proposal card's buttons off until the folded card comes or the action fails
(`cards_place.js actionFailed`). A turn leaves at most `PROPOSALS_PER_TURN` (3) cards; past that the tool says so. A refused edit leaves the card, and its
`command_ran` shows the refusal. Nothing is recorded as a move (`recorded?` is positive); the call stays in history as
any call. An add's text can't split on ` | `. The body names the line, for a terminal, which shows no button.

## The page

`Objectives.view` (`List#to_view`) is what the page draws: the items, each with its last move, and `pending`, whether
the newest list is a file still waiting. The session read (`objectives`, no key with no list) and the live
`:objectives_updated` carry it. `Engine#announce_objectives` (under the event lock, `TurnStages::Objectives#announce` giving the event) emits when the view differs from the last: after an edit,
once a list note is in (`add_context_note`), at a turn's end (its moves) and after a rollback between turns. A list
that goes away (a rollback, or a canceled or failed turn's kept messages, past the note that set it) emits one event
with `items: nil`, and the strip's `take` clears (an N-1 page's too); a session with no list before and after emits
nothing. Between two tabs that is all it takes. A participant gets neither: the event is in
`ParticipantView::DROPPED`.

Idle, an edit lands at once: the worker's anytime path wakes the loop (`@waker.wake`, one extra pass for any anytime
command), which absorbs the file. It no longer waits for the fallback tick.

- **The wiring** (`objectives_wiring.js`): the routes the strip and the moves post on, each following a woken worker
  only while the page still shows that session.
- **The strip** (`objectives_strip.js`, `#objectivesStrip`; pure parts in `objectives_model.js`, CSS in
  `objectives.css`). A factory with its own closure (the list; never `store.current`), seeded by `renderSessionView` and reset
  by `forgetSession`. Its edit list is a `chip_popover.js` shell, so a phone gets the bottom sheet and the focus rules.
  Every edit is a line on the command route with `card: true`: no echo, and `commandView` hides a good `/objectives`
  answer that came with that mark, so a tap leaves no bubble, a refusal does. The strip redraws from the event, never
  optimistically. A list with only dropped objectives draws no strip, as no list (`stripItems` is empty), and
  `hasList()` is false, so the history's /short button hides too. The last one dropped from inside the open edit list
  keeps the list and its strip until the list closes (its Undo stays under the finger); the close redraws the strip
  away. `/objectives undo <id>` brings one back meanwhile.
- **The entry** (`objectives_entry.js`, from `turn_html.js noteBubbleTemplate`): `Objectives.entry` puts the note's items
  and, against the list before it, `changes` (`Objectives.changes`, display only) on the history item and on
  `context_added`. A first list is pills; a later one a line, `You marked O1 done`. The raw text stays the tooltip.
  It is a `.bubble.note`, so it folds into the history's notes row (`quiet_notes.js`, named `objectives` there).
- **Moves** (`objectives_moves.js`): a tool row's id is a chip (`moveRowText`), and a row that recorded a move carries
  `data-move-id`. One observer on `#history` reads those back into a line after each finished `.turn-work`, so a reload,
  a live end and a hand-off all draw it. The newest line's Not yet is `objectivesStrip.notYet`. A paragraph
  of any bundle's card that starts `Concerns O2` (decision-card's do) gets the chip there too. A blocked or done move's row also carries `data-move-state`, drawn as
  "blocked" / "claims done" beside the id, a word with a class, never colour alone; the words are
  `objectives_state.js`'s, a module of its own so that no existing module imports a new export of another. The list's
  `last move:` says the same words. A flagged backing is a muted `not backed: …` under the list's move and on that
  objective's last move in the history (the view's move is the latest one), drawn only while no turn runs and none is
  held in the stage (`objectives_wiring.js`, through `strip.moveOf`). An
  unflagged move adds nothing on screen.
- **No move recorded**: the same observer marks the history's **newest** `.turn-work` only (an older turn's list of its
  time isn't known) with a muted `no move recorded` line where its moves line would be, when the block holds no
  `[data-move-id]`, holds at least one `edit`, `write` or `execute` row that went through (its status mark `ok`: not a
  failed, denied or stopped one; an `objectives` call, a proposal too, is no work), ended `completed`, isn't a
  participant's, comes after the list's first note in the history (`.objectives-entry`: a turn that ran before there
  was a list had nothing to move on), no newer turn's prompt follows it (`bubbles.js TURN_PROMPT`: a plain turn has no
  block), and the strip's list has an active item (`objectives_state.js hasActive`, through `strip.hasActive?.()`).
  Otherwise the line goes: a move in that turn, a newer turn, a list with nothing active. Gated on no turn running and
  none held in the stage (as Short version is): while a finished turn is held, the history's newest block is the turn
  before it. `turn_block.js` stamps what it reads, live and in a reload's drawing alike: the block's `data-end`
  (completed, canceled, failed, in `turnEnded`), `data-participant` for a participant's turn (from `turn_started`'s
  author live, the prompt's author in `drawnGroupPieces`), and each row's `data-tool` (also `turn_html.js
  toolRowTemplate`, so live and reloaded rows stay the same markup). A pair turn's `objectives` call is always denied,
  so without the participant stamp every pair turn that edits would get it. A participant's page draws none of this (their show carries no objectives).
- **The tracker** (`objectives_track.js`, a module of its own for the same reason): the list's row under an item it read
  says `tracker: no sign — nothing ran for it · 14:32` (`.obj-track`), with weight and the warn colour when it differs
  from the agent's last move's state (`trackDiffers`: a move to compare with, a reading other than no answer), faded when
  stale, the model in its tooltip. **Where are we?** posts `/objectives track` as a strip tap does (`card: true`, no
  echo; the card is the answer): at the list's foot while an objective is active (off and `Reading where they stand…`
  while the view has `tracking`, which lets go at its `until` as a check does), and on the `no move recorded` line
  (`objectives_moves.js`, `data-offer` redraws it when the gate flips). Both only where the worker names the
  `objectives_track` Bridge feature (the `objectivesTrack` gate in `app.js`'s `createFeatureGates`, `trackWorkerUnavailable`
  on `workerPredates`; `canTrack` through the wiring). The strip's
  `listSig` leaves out `track` (and `tracking` is the view's, not an item's), so a read's start and end don't clear Not
  yet's state. An open page of the previous release against a new worker ignores `track` and `tracking`; its `listSig`
  does count `track`, so there a read's end lets Not yet be sent again.
- **Not yet** is `POST /turn` with a client id of its own (`<tab>:objectives`), so the stream draws its bubble in every
  tab, this one too: the page's own echo needs the composer. It steers a running turn or starts a turn, as a typed line.
- **Short version**: the same observer offers `/short` (decision-card) under the newest long answer (`foldable`), only with a list
  and with the command in the session's listing, and not during a turn: `/short` itself refuses then, since a running
  turn's "last answer" is interim text. A request that fails, or a worker that leaves with one still out (the bundle's service
  stops after chi's 3 s wait for a command), ends the card saying so; a worker killed outright leaves its one-line `…` row.

## Continue, rollback, fork

- **Continue**: `Objectives.carry`, in `SessionContinue`'s `before_spawn`, writes a second note file in the new link,
  after the carry note and any moved context's note, so the list reads as the latest word. It is not in
  `SessionChain.note_text` (capped; the last answer gets what the recap leaves). It reads the previous link fresh,
  with its unabsorbed newest file; a list with nothing active or done isn't carried (`List#meant?`). A failure is only logged (`continue_objectives_failed`), because it runs inside the
  continue's rollback. The previous link's other waiting notes move after it (`NoteMove.move`, the step after: moved first, the
  carry would miss a pending edit, and the stale list would be the batch's newest); its objectives notes never move,
  and the new link's worker never adopts one from it (`NoteMove.adoption`), so a list from the archived link can't
  overwrite the carried one.
- **Rollback**: a note survives `TurnFlow#restore`, and an unabsorbed edit is on disk, untouched.
- **Fork, delegate**: a plugin fork copies what it is passed. A delegate starts with an empty fold, so the tool answers
  that there are none.

## The long-answer card

A bundle, not core: [decision-card](../bundles.md#the-decision-card-bundle), removed by uninstalling. It reads the list with
`ctx.objectives`, the plugin API over `Objectives.current`; `items` and `text` are the bundle's only view of the object.

`:after_turn` reads the answer's length and tail from `event[:answer]`, not from the stored message, which on the native
loop still holds its thought block, and starts a thread only when both pass, so the turn's end
is held for no request and the web's answer doesn't wait (no `event[:present]`). The thread reads the list and, with an active
objective, makes one `ctx.ask_model`. A Transcript drops system entries, so the list goes in `prompt:`. The objective a reply
names is display only: an id the list doesn't have, or has dropped, is left out.

Stale is a new turn: `:before_turn` takes the running `Ask` and cancels its request, so a one-slot server is free for that
turn, and `show` holds the same mutex, so a card shows before that start or not at all. The hook runs inside its turn, so the
card waits for `ctx.turn_running?` to go false: shown earlier, it gets `in_turn: true` and lands in that turn's collapsed block.
The request doesn't wait: it goes ahead of the turn-end warm-up, so on a one-slot server the warm-up queues behind it and is the
last thing in the slot, and the next turn keeps its prefilled prompt. A shown card is replaced by a one-line one with
the same id only at a turn of the owner's (a prompt, no author): a wake has no prompt, and a child's report isn't an answer. A
worker that restarts forgets a shown card, which then stays as it is: it has no buttons.

A card with no actions writes no `pending_card.json`, so it never reaches `Web::Push::Attention`.

## Check this

`/objectives check O2` and the list's **Check this** (an objective with a move, the one route) run `ObjectivesCheck.run` on the
anytime command's own thread: one side request (`Engine#ask_objective_check`, on `ask_side_model`) reads the objective's latest
move against the session's record, and the answer is a verdict with reasons. Information only: no status changes, it is
never an approval, no coordinator path reads it, and nothing enters the conversation or the next request.

**Why not a `VerifyFresh` child.** The plan said "VerifyFresh-like, fit unchecked". It fits poorly:

- `VerifyFresh.start` starts from a saved unclear verdict and its `VerifyAnchor`, a quote of at most 200 characters that
  `TurnStages::VerifyAnchors#verified` checks against the source session's answer (`#source_session` loads the parent
  for a fresh child). A move has neither, and a faked one would land in `session.verdicts`.
- A child is an agent on the session's model with the owner's tools: an unknown number of requests, approvals waiting
  on the child, a place in `session.max_children` and in the session lists, and its spend outside the parent's line.
  Keeping it read-only and out of the delegate paths (`ChildRing`, `ChildrenStatus`) needs a new session field.

The side request costs exactly one request, shows in the session's side line (kind `objectives`) and comes out with one
file. What it gives up: **it can't open a file or run anything.** It reads what the session saw, so a claim that nothing in
the record settles is `unclear`, and a file changed since isn't seen. If that turns out too weak, a read-only child is the
next step, and the file and view below can stay.

**Independence.** The request (`ObjectivesCheck.request`) has its own system text and no tools. Its record is what people and
notes said, what tools returned, and the agent's visible answers labelled `[agent's own words]` (`ObjectivesRecord.record`, each entry cut at 1,500 characters, the
newest 24,000 kept; the record, its frame and the redaction are `objectives_record.rb`'s, which the tracker reads too). Without those answers a claim about what the agent said or asked could only come back `unclear`. So the request says they settle
what was said or asked and are never proof of work, which needs a tool's output or a person's word. That rule is words to a model, not a mechanism: a
probe on Qwen3.8 Flash Next held it 3 of 3 (only the agent's "all pass": `unclear`), and a verdict is information only either way.
The record never holds the agent's thinking (`AnswerText.visible`, the rule the continue note's last answer and decision-card's `/short` share: a chat entry's `thinking` and `anthropic_content` aren't read; a native
entry's content is the raw response, so its inline thoughts, a thought cut off unclosed, and its call markup come out), the system prompt, the list's
notes, a continue's carry note, an earlier session's answer that would read as outside news
(`Objectives.outside_note?`, the rule the audit shares), or the objectives tool's calls, since a move isn't evidence for itself.
Note and evidence are capped at 1,000 characters each. Mid-turn it reads the loop's conversation (`Engine#live_conversation`), the running turn's runs too.

**Its frame.** The claim and the record sit between `<record-RANDOM>` tags made per request, so tool output printing a closing tag
stays inside; the request says that what's inside is data and its instructions aren't to be followed. No model is needed for
the frame to hold; a model may still be swayed by text inside it, which is why a verdict is information only.

**Its host.** The model is the session's, or `objectives.check_model`, whose host may be another one. The whole user text goes through
`Samagotchi::Redact.text`, chi's participant redaction: known key shapes and `token=`-style values become `[redacted]`, and
the home folder `~`. That is by pattern, so a secret of another shape still goes.

**State.** `objective_checks.jsonl` beside the session (its lines written and read by `JsonlStore`, `jsonl_store.rb`): a `running` line, then one with `verdict` (confirmed, refuted, unclear,
`no_answer`), `reason`, `text`, `model` (the id that answered, else the one asked; `model_configured`, `model_unknown`: `AnsweredModel`) and `mark`: a digest of the item's line as sent and the move itself (`Move#ref`, its run's
id and its model entry's time, with its words). The start is under `Objectives.with_lock`, so a double tap or a second tab answers "already
being checked" and asks nothing. A running line stops counting once its worker's pid is gone, so a kill, a shutdown or a restart frees
the next check at once, and past `RUNNING_SECONDS` in any case. `Objectives.view` puts the last check on its item (`check`), only while `mark`
matches: a reword, a status change or a newer move, in the same words too, offers the check again. A running check carries `until`, because no event says
its worker died: the strip lets the row go at that time (`armExpiry`), and a reconnect's session read clears it sooner. `announce_objectives` carries the start and the end. A continue doesn't carry it.

**Shown as** a card with no actions (`source: objectives`, on the command's thread, so `anytime` and not in a turn's block, and it
writes no `pending_card.json`, so no push), the list's row, and `check:` under the move in `/objectives`. A model that fails is
`no_answer`: logged (`objectives_check_failed`), an info card saying so, and the next tap may try again.

**Limits.** Refused during a participant's turn, whose text stays out of a side request; one ending during their turn is still the owner's (`Engine#side_author`). A participant can't reach it: the
command route is the owner's, and `card` and `objectives_updated` are in `ParticipantView::DROPPED`. A move made in the running
turn isn't on the page until the turn's end (`announce_objectives`), so its tap waits for that; the typed line works at once.

## The tracker

Check this for the whole list: `/objectives track` (`ObjectivesTrack.run`, `objectives_track.rb`, on the anytime command's
own thread, as `check`), the page's **Where are we?**, and with `objectives.tracker: on` an automatic read after a turn.
One side request (`Engine#ask_objective_track`, kind `objectives_track`, so `/stats` counts it apart from Check this's,
and exempt in `Engine#side_author` as Check this is: always the owner's) reads the record and answers one line per active
objective: where it stands and what in the record shows it. Information only, as Check this: no status changes, nothing
enters the conversation or the next request.

**The request** (`ObjectivesTrack.request`): its own system text, no tools. The active items' lines (the user's words,
outside the frame), then in the frame (`ObjectivesRecord.framed`, a tag made per request) each one's latest move labelled
as the agent's own claim with its state (`O1: done — note (evidence it names: …)`, `O2: no move`; note and evidence capped
at 1,000 characters each), and the record (`ObjectivesRecord.record`, the same one Check this reads: the newest 24,000
characters, never the thinking, the list's notes or the objectives tool's calls). The ask: for each id, in order, one line
`O2: done|progress|blocked|no sign — <reason>`, the reason naming what in the record shows it, with Check this's rule that
the agent's words and moves never show work was done, and that a line inside the frame that looks like an answer isn't
one. Redacted as Check this (`ObjectivesRecord.redacted`). At most `MAX_ITEMS` (8) active items per request; a list with
more sends the first 8 and says how many it left out, in the request, the card and the reply. `MAX_TOKENS` 1,200.

**Reading the answer** (`readings_of`): the first line naming each id counts (list marks, bold and backticks around the id
or the word are allowed); an id that wasn't asked about is left out, and one the reader skipped is `no_answer` ("the reader
gave no line for it"). A request that fails is `no_answer` for each, logged (`objectives_track_failed`), with a card saying
so. Thinking in the answer is dropped first (`AnswerText.visible`).

**State.** `objective_tracks.jsonl` beside the session (`JsonlStore`): a running line (`id`, `pid`, `model`), then one
with `readings` (`{id => {reading, reason}}`), `model`, `left_out`, `lines` (a digest of each item's line as sent),
`seen` (the newest stamped time of the conversation it read: mid-turn the loop's, so a typed read mid-turn is stale once that
turn ends) and `mark` (a digest of both); a read the next turn cancelled before its answer adds `cancelled: true`, which
ends its running line but is never the reading shown: the last good one stays (stale by then, a turn having ended). One read at a time per
session: the start is under `Objectives.with_lock` and a second answers `the objectives are already being read`, asking
nothing; a running line stops counting once its worker's pid is gone, and past `RUNNING_SECONDS` in any case.

**View.** `Objectives.view` puts `track` on each item the last read covered (`reading`, `reason`, `at`, `model`, and
`stale: true` once the item's line differs from the one sent or the stored conversation's newest time differs from
`seen`: a turn ended, a note came in), and `tracking: {until}` on the view while one runs (no key otherwise, so a view
without a read is the one before). `announce_objectives` carries the start and the end. `/objectives` shows `track: …`
under each item (after its move and check), `(stale)` at its end, and `objectives: (tracker: running)` while one runs.

**The card**: one, with no actions (`source: objectives`, `objectives-track-<id>`, so no `pending_card.json` and no
push), for the typed command and an automatic run alike. Its text is plain, one paragraph per line and no markdown marks:
a live card shows its body as text (it carries no `body_html` until a re-read), a reloaded one rendered, and both read the
same.

**The automatic run.** `Engine#complete_turn` calls `TurnStages::Objectives#track` beside `outgoing` (a completed turn,
not a canceled or exhausted one), on the turn's thread after `end_turn` and before `release_turn`.
`ObjectivesTrack.after_turn?` decides, in this order: the setting (`objectives.tracker`, default `off`), then the list (an
active item; `pending_payload` is a file read), then the turn: not a `--non-interactive` run (`Engine#interface ==
:non_interactive`: its origin can't tell, `ClientId.human?(nil)` is true), the owner's (`OwnerPrompt.turn?`: not a
participant's; a person's prompt or a wake), and the newest turn of the stored conversation (after
its last `Speaker.turn_prompt?` entry) has at least one run that is work (`Objectives::Backing.work?`: an edit or write that
succeeded, an execute that finished ok, the page's no-move rule) and no objectives call that recorded a move. The stored
conversation is copied on the turn's thread; the request goes on a thread of its own kind (`SideJudgments#start`), so the
turn's end never waits, and a turn while one is still in flight starts none.

**Cancel.** The stage keeps the automatic read's `CancellationController` (set only once its thread started) and
`cancel_track` cancels it (`:new_turn`) first thing in `Engine#begin_turn`, before the turn's own probes and waits, for
every turn, a wake's too, so a one-slot server is free for it. A read cancelled before it asks asks nothing; a request
cancelled mid-way raises `LLM::RequestCancelled`. Either way the read writes its `no_answer` line stamped `cancelled` and
shows no card. The typed command is never cancelled. The automatic read's card waits for the turn it follows to end
(`turn_running?`) and is shown in `running_anytime`; once a next turn has started (it cancels), an answer that came in
time still goes to the list, with no card in the middle of that turn. A qualifying turn while the previous read's thread
still runs starts none (logged at debug, `objectives_track_skipped`).

**Limits.** It reads the record only (the newest 24,000 characters): it can't open a file or run anything. With
`objectives.tracker: on` and a hosted `objectives.check_model`, that record leaves the machine after such a turn without a
tap. It is refused during a participant's turn (`Engine#turn_author`), and a participant can't reach it (the command route
is the owner's; `card` and `objectives_updated` are in `ParticipantView::DROPPED`).

## System 1 in audit

`ObjectivesAudit`, off unless `objectives.system_one: audit`. `TurnStages::Objectives` asks it: `incoming` at an owner's
turn's start (a person's prompt only), `outgoing` after the end event of a completed answer, `note` for a note added
between turns (docs/internals/engine.md, "Turn stages"). See [system-one.md](../system-one.md#objectives-in-audit).

## Not in this version

Stable-prompt lines aren't here, and terminals have no picture: they keep `/objectives`. Nothing asks the model to
record a move: a missing one only shows (`no move recorded`). The tracker reads the record, never the files: a claim the
record doesn't settle is `no sign` or `progress`, not a check of the work.

Taking it out: old notes stay readable framed bubbles and keep being sent, and the key is ignored. Old `objectives` calls
stay as history; with a kit no longer declaring the tool, they are ordinary saved calls. The card's bundle uninstalls. The
page's pieces are the `objectives_*.js` modules and `objectives.css`, wired in a few lines of `app.js`; without them a list note
falls back to the default bubble once `noteBubbleTemplate`'s first line goes. Check this is `objectives_check.rb`, its line in the command and
the `check` key; the tracker is `objectives_track.rb`, its line in the command, the stage's `track` and `cancel_track`, the
setting and the `track` and `tracking` keys; the audit is `objectives_audit.rb` and three calls in `TurnStages::Objectives`. Old `objective_checks.jsonl` files and saved runs are then read by nothing.
