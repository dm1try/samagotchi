# The web frontend: where state lives

A map of `lib/samagotchi/web/public/` for whoever changes it: where the page keeps what it knows, how a change
reaches the screen, and the guards every new piece should use. The modules' own header comments say what each one
does; this page says how they hang together. The server side is [architecture.md](../architecture.md) (Web);
the working set's overlay is [working-set.md](working-set.md), participants are [participants.md](participants.md).

No build step: `index.html` loads ES modules as they are, with lit-html (`vendor/`) as the
only library. Pure modules (`*_model.js`, `session_state.js`, `sessions_list.js`, `turn_range.js`, …) touch no DOM
and have `node --test` specs under `spec/web/public/` (happy-dom for the DOM ones); the pages as a whole are covered
by `npm run e2e` (`spec/e2e/`). `app.js` has no unit spec of its own; `viewer_boot.test.js` boots the whole page
(`page_boot.js`, happy-dom, in a process of its own) for what each viewer gets (The viewer, below).

**Every module has a size cap, `app.js` its own**: `npm run lint` fails past `max-lines` in `eslint.config.js`
(counted as `wc -l` counts, comments and blank lines too). Every `public/*.js` module: 1200 (`samagotchi/module-size`,
about 10% over the largest, `turn_block.js`), so a module near it splits rather than becoming the next `app.js`.
`app.js` (`samagotchi/app-size`): 1527, its size once the armed Revise went into `revise_arm.js`; down from 1533, its size once the setup row's drawing went into `init_row_view.js` and the away list's wiring landed; down from 1540, its size once the composer-drafts shims for an older cached `session_actions.js` went; down from 1547, its size once the composer's writes went into `drafts.js` and continue →'s draft guess went; down from 1577, its size once the views by hash went into `views.js` and the pages' wiring landed; itself down from 1637, its size once the diagrams' wiring went into `diagram_wiring.js`, itself down from 1638,
its size once the lightbox went into `picture_viewer.js`, itself down from 1649, its
size plus 50 once the session-open flow went into `session_sync.js` and `session_view.js`, itself ratcheted down from 2000, itself down from 2250 when the versions, the owner's claim links and
Verify, the composer's mode and the strip's hide went into modules of their own. A new feature goes into a module of
its own, wired from `app.js` in a few lines; a refactor that shrinks `app.js` ratchets its cap down with it. Never
raise either: extract instead. Ruby's twin is `Samagotchi/FileSize` (docs/testing.md, File size).

**New exports go in new modules.** An `npm test` ratchet parses every public module and compares existing modules'
exports with `spec/web/public/exports_baseline.json`; `release:bump` refreshes the baseline. Its `ALLOWED` entries
name the file and export and carry a one-line reason. The static JS is served at unversioned URLs. Today every load revalidates
(app.rb `serve_static` sends `Cache-Control: no-cache` with a content ETag, and `sw.js` has no fetch handler), but an
open tab still holds the modules it loaded, and a proxy that ignores `no-cache` can serve an old one: a new export
on an existing module, imported by a new version of another, then finds the old module without it and blanks the
page. A factory dep a new version stops passing is the same hazard the other way round: the store's redraws took
`updateInfoBar` and the chip controls out of `stream_handlers.js`'s deps (and `updateInfoBar`/`updateComposerMode`
out of `send_turn.js`, `session_actions.js` and `lists_view.js`); a page loaded before keeps all its old modules
until a reload, so the risk is a mixed cache, not an open tab. An export a new version stops importing stays in the
baseline for one release so a cached previous module can still import it; once that release is outside N-1, remove
the shim and refresh the baseline. `answer_fold.js` and `agent_rows.js` draw a delegate report's and a peer answer's
row (its element and words); `quiet_notes.js` supplies the notes row's words, and `agent_runs.js` owns the notes rows,
reports and peer answers (The notes rows and the run line, below). `details_motion.js`,
`turn_range.js`, `history_reveal.js`, `latest.js`, `session_payload.js`, `method_api.js`, `stats_command.js` (the owner's typed `/stats`: a command bubble with the route's `text`, the terminal's words made by chi web, so no line of it is written in the page; a failed read shows the server's words and keeps the draft), `page_presence.js`, `slow_open.js` (times an open from the click; a slow one goes to the log with a presence report), `init_row_view.js` (the setup row drawn from the stream's events), `away_wiring.js`, `away_view.js`, `away_model.js`, `away_asks.js`, `away_place.js`, `press_guard.js`, `hold_screen.js` and `open_address.js` (While you were away, below), `session_store.js`,
`session_fields.js`, `feature_gates.js`, `running_now.js`, `running_now_model.js`, `running_now_data.js` and `running_wiring.js` (Running now, below), `task_badge.js` (The cards' background tasks), `revise_stack.js`, `answer_turns.js` (which turns' final answers can be acted on: one rule for every button in the row under an answer, pure), `revise_switch.js`, `revise_arm.js` (the answer the next message revises: its chip, let go once the box is emptied), `message_actions.js` (The bundles' buttons on an answer, below), `message_action_key.js` (its stored key), `shell_command.js`, `stale_params.js`, `popover_modal.js`, `sheet_veil.js` (the layer under a phone's sheet), `more_sheet.js`, `delete_sheet.js` (The delete sheet, below), `stop_sheet.js` (The Stop sheet, below), `removal_sheet_model.js` (its words: rows, button words, the archive model, the toast; DOM-free), `running_tasks.js` (a delete's or archive's tasks: their line and the toast's suffix; DOM-free, so `stop_sheet.js` and the delete sheet share its cut), `schedule_name.js` (a schedule's name — its title in quotes, else its short id — shared by the Stop sheet's schedules' line and `schedule_marks.js`), `hash_intent.js` (what the hash asks for: session, all, start or keep), `views.js` (the views by hash, in one place: All sessions at `#/sessions` opened, closed and left; a page at `#/p/NAME`, read before the session intent, `hashIntent` calling it `keep`: `body.page-view`, Back to where it was opened from (kept in the history entry's `history.state.from`, so Back and Forward keep it), the session's hash not written while a view owns the URL (`keepSessionHash`), a session picked leaving it; the Pages list at `#/pages` the same way, `body.pages-list`, and the pages pill pressed on either; the session's `#/s/<id>` written; a hash change applied and selected; app.js makes it after the lists and hands its functions lazily to what it made before), the page's modules `page_route.js`, `page_view.js`, `page_model.js`, `page_newer.js`, `page_blocks.js`, `page_table.js`, `page_table_model.js`, `exact_json.js`, `page_session_cell.js`, `pages_model.js` (the page's one list of pages), `pages_list.js` (the Pages list at `#/pages`, read by `views.js` beside a page's hash), `pages_wiring.js` (`wirePages`: the pill, the list, the view and the links, one call in app.js), `page_links.js` and `page_params.js` (a page in chi web: [pages.md](pages.md#chi-web)), `worker_features.js`, `version_notices.js`, `owner_claim.js` (its `showPending` calls the injected `keepSessionHash`, following `views.js`'s rule not to write the session hash while a view owns the URL), `owner_verify.js`, `composer_mode.js`, `strip_hidden.js`, `block_open.js`, `text_roots.js`, `block_source.js`, `block_frame.js`, `block_host.js`, `block_watch.js`, `card_stamps.js`, `recap_stamp.js` (a saved recap's place by its `opening_id` stamp, else its count), `inline_widgets.js`, `widget_walk.js`, `widget_picks.js`, `history_shape.js` (the history's shape, live against a reload: the e2e reload checks and the opt-in reload check share its normalizer and its `ACCEPTED` allowlist), `turn_pieces.js` (a finished turn's one order and its answer rule: the live hand-off's `handOffOrder` and `turnEnded`, and a reload's `turnHistoryNodes`), `reload_check.js` (the opt-in `web.reload_check`: after the stage's hand-off, the turn against a reload of it, the counts posted; the history without its cards and questions, and those as data: the page's `card_registry.js` against one seeded from the read, this turn's entries, a capped read's missing keys skipped), `turn_drawing.js` (a finished turn's drawing, `turn_drawings` in the show: its fold into steps and its end kind; `turn_block.js` draws it), `stage_stall.js` (the stage's quiet signal), `stage_quiet_clock.js`, `stage_dom.js`, `stage_answer.js`, `stage_pager.js`, `stage_cloud.js`, `stage_handoff.js`, `stage_place.js`, `stage_probe.js` (the stage's features: below, The stage's modules), `card_kinds.js` (what a card waits as, from its data: the kind, approval and folded-row text the stage's registry takes; the node's read is its cross-check), `card_registry.js` (the open session's cards as data, an observer of the stream's card events and a read's seed: Where state lives), `history_end.js` (the stage's one move of pieces to the history's end), `stage_opened.js` (a running turn opened in the history while a card waits: the lead-in bubble, the moves, the end fold), `stage_asking.js` (the stage's docked card and its fold: the docking and lead-in rules, the opening, a waiting card's own toggle, the folded row's text per kind, the fold's choice, reveal and the docked card's fold; `stage_view.js` wires it), `stage_waiting.js` (the stage's waiting cards as data, keyed by `data-qid` / `data-card-id`: kind, docked, approval, the stage's order, the shown card and its pager, the docked card's fold, kept for this tab in `chi_asking_fold:<session>`; `front`, `count`, `shown`, `blocking`), `stage_cards.js` (the cards that wait in the stage: `PENDING`, `ASKS`, `waitsInStage`, read by `stage_model.js placeKind`), `resync_reach.js` (a re-read that can't reach chi web keeps the drawn history; the status chip says retrying / offline, outside a turn), `session_sync.js` (the open session's sync: `select`, `resync` and its retries, the stream's life and a dropped stream's reconnect from its last event, `streamDropped`; the stream handle and the re-read bookkeeping are its own), `session_view.js` (the open session's view: `renderSessionView` draws a read, `forgetSession` resets the page for another session, `readTurnEnd`, `endTurnView`, `capturePlace`; app.js makes both right after the cards, each reaching the other and the later views through getters), `reader_place.js` (the reader's place across a full re-render: the turn element at the viewport's top as turn, role and offset, put back after the history, at the render's end and over a settle window of 1.5 s that the reader's first wheel, touch, key or pointer ends; with no place, on a first open or for a reader at the bottom, the end is held over the same window, as fold rows and copy buttons land after the draw: until the view stands short of it, and never against `data-reading` or `data-following`), `participant_main.js`, `participant_bar.js`, `viewer_self.js`, `participant_history.js` (a participant's ↑/↓ list), `stage_owner_wait.js`, `participant_revise.js` (a participant's page: The participant's page, below), `ws_timeline.js`, `ws_cards.js`, `ws_peek.js`, `ws_part_peek.js`, `ws_reader.js`, `ws_way_in.js`, `ws_item_sig.js`, `ws_markdown.js` (what chi has of a working-set item: below, The working set's reader), `session_prefs.js` (a session's own view settings, `<key>:<session>`: Storage keys, below), `ws_sections.js` (the working set's head view: its sections from the prompt's parts, [working-set.md](working-set.md), The head view), `ws_order.js` (the working-set list's order: last touched first, held while it is open, [working-set.md](working-set.md), The list's order), `ctx_tokens.js` (the context's token count beside its %: `ctxTokens`, below), `stage_view_memory.js` (what was opened of a running turn, per session, in memory: Where state lives), `peer_data.js`, `peer_exchange.js`, `peer_note.js`, `peer_links.js`, `peer_text.js`, `peer_row.js` (a peer's send and answer in the conversation: The peer exchange, below), `peer_chip.js` (a paired peer's one chip in the session bar: The peer exchange), `peer_wait.js` (the chip of a peer
the session waits for, its popover and Cancel: The peer exchange), `peer_chip_kind.js` (the peer chips as a kind of the context chips: The peer exchange), `plugin_chip.js` and `plugin_chip_kind.js` (a bundle's own chip, its card and buttons, and its kind: The peer exchange, the plugin chips), `plugin_panel.js` (a bundle's declared panels on the bars: below, The bundles' panels), `view_panel.js` (a view panel: its asks, lines and guards: The bundles' panels), `reply_drawer.js` (a command's reply drawn in a popover: its rows, forms, the value shown once; The bundles' panels), `participants_feed.js` (the owner's participants' names and claim target), `damaged_session.js` (a broken session's row, `damaged` in the summary: its error badge, the words a tap shows in place of opening it: a notice from `select`'s guard in `session_sync.js`, which puts the URL back on the session still open, a toast in All sessions, which stays open (`lists_view.js`), and a read's 404 `damaged` for a link or a reload on it; a row a worker runs opens, as its next save heals the file),
`context_groups.js` (a bundle's sources folded into one chip: its rows, chip and list, pure: The peer exchange, the source kind), `peer_mailbox_api.js` (the chip's message and Unpair calls), `picture_viewer.js` (the picture viewer, `#lightbox`: below, Picture viewer), `pan_zoom.js` (its maths, pure), `diagram_wiring.js` (`wireDiagrams`: the block host with the viewer as its `openPicture`, the viewer closed on a theme change, the regions' layer given to the viewer; the viewer itself stays made in app.js, which `createSessionView` reads first), `block_regions.js` (a renderer's regions cleaned, pure: [block-renderers.md](block-renderers.md#regions)), `region_hit.js` (their hit test, the arrow keys' nearest region and the reveal under the card, pure), `picture_regions.js` (the regions' layer over the viewer: below, Picture viewer), `no_contact_fill.js` (a text field that isn't a contact form: autocomplete off and a name with no contact word, against iOS Safari's AutoFill Contact bar; a template's fields carry the same attributes, and its spec checks the page's markup for them), `drafts.js` (the composer's drafts: The drafts, below), `draft_follow.js` (a continue made elsewhere: the drafts to hand over, pure), `draft_keys.js` (their storage keys, so `session_prefs.js` sweeps them without a new export), `page_leaving.js` (`watchLeaving`: whether the page is going, one instance for the drafts and the start page), `unanswered.js`, `resend.js`, `known_send.js`, `private_line.js` and `draft_id_key.js` (the lines on their way, sent again after a reload: The drafts), `served_ref.js`
(`isServedRef`, which the stream's `generation_completed` reads, beside a `modelServed` already set, for a served
model's `modelServed`), `answer_write.js` (the answer's live write onto its bubble, kept in its own module so a new `markdown_place.js` or `block_fix.js` importing it never waits on an old `answer_refs.js`) and the `objectives_*.js` modules are new modules for that reason, and so are `model_switch.js` (the "may /model run here"
rule, the bar's name wiring, a pick's registered lines), `model_mark.js` (a `/model` switch's mark), `confirm_block.js`
(a cache confirm's warning block) and `cache_cost_text.js` (the ⚙ panel's cost sentences). The last four `block_*` draw fenced blocks (`block_watch.js` finds and watches them, `block_host.js` is its frame drawer for a bundle's renderers): [block-renderers.md](block-renderers.md). `inline_widgets.js` is its core drawer for `chi-ui` blocks, drawing `widget_walk.js`'s and `widget_picks.js`'s widgets in a shadow root styled by `widgets.css`: [inline-widgets.md](inline-widgets.md).

## One page, every viewer

| Page | Entry | Model |
|---|---|---|
| **The main page**: the start page and a session page, the owner's and a participant's | `index.html` → `app.js` | **Render once, then patch.** A session's open (`session_sync.js` `select` → `resync` → `session_view.js` `renderSessionView`) draws the history from `GET /api/sessions/:id`; from then on each stream event changes the DOM in place (`stream_handlers.js`). The DOM *is* the log. The start page is the same app with `store.selected` null. |

A participant's link opens the same page: chi web serves them `index.html` stamped with
their viewer (The viewer, below), and their show and stream come from the worker's participant audience, filtered
there by `Web::ParticipantView` ([participants.md](participants.md#what-a-participant-sees)); what is theirs on the page is
`participant_main.js` (The participant's page, below). There is no second page: the participant page
(`participant.html`, `participant.js`, `GET …/review`) was retired in favor of the participant main page.

## Where state lives (owner page)

| Holder | What | Who writes | How a change reaches the screen |
|---|---|---|---|
| **The session store** (`session_store.js`; app.js `store`) | `store.selected` (the open session's id), `store.current` and `store.sessions` (below) | through the store only (see The session store); other modules get getters (`selected: () => store.selected`, `state: () => store.current`) or the store itself (`stream_handlers.js`, `send_turn.js`, `session_actions.js`) | the store runs the redraws that read what changed (below); nobody calls them by hand |
| **app.js module scope**: about a dozen top-level `let`s (`eventsControl`, `pageCapabilities`/`pageEditorUrl`, `scopeError`…); the open session's stream handle and re-read bookkeeping (`streamControl`, `resyncsInFlight`/`resyncAgain`, `resyncAttempts`) are `session_sync.js`'s, in its closure | the page's mode and its streams | their module only; other modules get getters and hooks (`sessionSync.hasStream()`: a stream object, also while it connects, the bar's streaming; `streamLive()`: it delivers) | the writer touches the redraw that reads it (`store.touch("infoBar")`: the stream; `version_notices.js` does it for the versions and its `restarting` set), or calls a redraw only it feeds |
| **`store.current`** (`session_state.js`: `emptySessionState` / `sessionStateFrom`; per field: `session_fields.js FIELDS`) | the open session's fields, about 40 (info bar, chips, verdicts, timing, worker, stream cursor) | `store.update` / `setStatus` from app.js, `stream_handlers.js`, `session_sync.js`, `session_view.js`, `send_turn.js` (`firstPreview`, `owner`), `session_actions.js` (`status`), `owner_verify.js` (`verdicts`, `verifyFresh`); `forgetSession`'s `replaceCurrent` (`session_view.js`). Two writers in place, on purpose (D8 in `FIELDS`): live_timing.js's `activeTurn`, verdict_fresh.js's running list | the store runs the field's redraws (`FIELDS[key].redraws`) |
| **`store.sessions`** (the hub's projection) | every card | `store.update({sessions})` from app.js: `openSessionEvents` (`applySessionEvent`), `refresh` (the list fallback), `addCreatedSession`, `views.js applyView` (re-sorted), `replaceSelectedCard` (`setLiveStatus` through `setStatus`, `readTurnEnd`, `setUsedMemories`), the stream's close (`withoutWorker`); `session_actions.js` (`setSessions`) | the store: `lists` and `infoBar`. **Always a new array**; an entry is replaced, never changed in place. `followSelectedSession` copies the open one's owner and worker (`fieldsFromCard`) and, when not streaming, its status (`setStatus(…, "hub")`) into `store.current` |
| **Factory closures**: the `create*` factories (popovers, panels, views) | each component's own state: open-for, busy, error, its own fetched list | the factory | an `onChange` hook back into app.js, or a getter the factory reads at draw time |
| **The history DOM** | the conversation as drawn (a running turn's reason bubble, `.bubble.said`, is live only: see A turn opened in the history): which turn a bubble belongs to (`data-turn-id`, `data-answer-turn`), what opens a turn (`TURN_PROMPT`, `bubbles.js`: a prompt or a wake's note, the same turns `Speaker.turn_opening?` counts for a card's `turns_since`), an opening's id for a card's and the saved recap's stamp (`data-turn-id` on a prompt, `data-opening-id` on a wake's note or `/more no`'s reason line; `card_stamps.js` places a snapshot's card after the stamped opening, `recap_stamp.js` the saved recap after the last turn it covers, each by its count (`turns_since`) only without one), kept command bubbles, which texts were shown, unnamed badges, folded answers, long prompts, delegate reports and peer answers (`.folded`, each behind its `.answer-fold` row; a report's and a peer answer's `.answer-fold.agent-row`), the notes rows over a stretch of background items (`.quiet-notes`, open by its `open` class, the items `.quiet-hidden`; never stored) and the run lines over a run with a report, a peer answer or a finished steps block in it (`.quiet-notes.agent-line`, its open segment its `data-open`, the closed segments' rows and items `.quiet-hidden`, a block under its line `.in-line`; never stored), Revise stamps (`data-revises` on a prompt; a Verify turn's `data-verify`) and the stacks' folded versions (`.stack-hidden`, `.stack-stub.open`); the switcher's version on view is `revise_stack.js`'s own (a copy `.stack-view` before the top answer, the top `.stack-swapped`; never stored) | `bubbles.js`, `cards_place.js`, `question_cards.js`, `turn_block.js`/`stage_view.js`, `answer_fold.js`, `agent_runs.js`, `revise_stack.js`, `stream_handlers.js` (a live `turn_completed`'s `revises` and `verify` onto its prompt) | read back as state: `turn_range.js turnElements` (one walker for a turn's elements), `keptCommandBubbles`, `seedSeenFromDom`, `nameUnnamedBadges`/`nameVerdictCards`, `answer_fold.js`, `agent_runs.js` and `revise_stack.js` (their observers decorate every path that fills `#history`; the stacks are `stacks()` of the stamps, read again on each change, never a store field), `history_reveal.js revealInHistory` (the one way a jump unfolds what hides its target) |
| **A drawn turn** (`turn_drawings` of the full read) | every finished turn, as live drew it: `turnGroups` groups by the stamps only, a turn's stamped items (`drawn: <turn_id>`) one group, and `turnHistoryNodes` draws it by feeding its drawing's events to a live turn block offscreen (`turn_block.js drawnTurnNodes`: the block's own handlers, as the stage's), the stage's extras (a reminder, merged lines, a card that waited when it arrived, an answered question) in the order live left them for the history (`turn_settle.js settleOrder`, pure: from the drawing's `part_settled` and question events, whether the turn was opened, and whether a question had a lead-in) and the end as live, then the answer, the merged lines and the steps' texts from their saved items (markdown, refs). Each of its top-level elements carries `data-drawn`: `cards_place.js` leaves that turn's in-turn CardStore entries (`of_turn`) to it, and a kept reminder bubble of that turn (`data-turn-id`) stays out after a resync. chi web sends a drawing for every finished turn (one made from its messages where live wrote none): `drawnGroup` pairs the record the end names (`end.record_id`, by place for a turn saved before turn ids), else by the turn's id, and the answer's `data-answer-turn` is the end's own `turn_id` only (a made-up id, `m…` or `…~N`, keys none: no Revise). Nothing is rebuilt from messages: an item that comes unstamped is a `plain` group drawn as a plain row of its text (its prompt or answer bubble, no steps), the running turn's as expected (`runningTurnId`, the show's `current_turn`: it has no line yet), any other a miss, marked `data-undrawn`, logged once per render (`console.warn`) and counted by the reload check (`undrawn`), never a throw; a drawing with no parts (a minimal line) draws its prompt, answer and end | chi web (the show) | `renderHistory`, the reload check's render |
| **The cards as data** (`card_registry.js`; app.js `cardRegistry`) | every question, continue offer and plugin card of the open session, keyed as `stage_waiting.js` keys them (`q:<id>`, `c:<id>`, `continue`): its kind and folded text (`card_kinds.js`), status (pending, answered, cancelled; resolved or dropped for the continue offer; asks or shown for a plugin card), `of_turn`, `opening_id`, step, `relayed_to` | `observeCards` around the stream handlers (outside the participant wrap: the page's handler first, then `apply`), so a read's replay feeds it too; `session_view.js renderSessionView` seeds it from the read right before the replay (`seed`: CardStore's listing, the pending question, the continue offer; it replaces), `forgetSession` resets it. Idempotent: a merge per key, a final status never back to pending, the first `of_turn`/`opening_id`/step kept, so seed then replay is what live holds. A question still pending at its turn's end is cancelled (the page cancels the card, no event comes) | an observer: nothing on the page draws from it; its one reader is the opt-in reload check (`reload_check.js`: this turn's entries against a registry seeded from a fresh read). `stage_cuts_parity.test.js` checks it against the stage's waiting cards at each cut, `card_registry.test.js` the events against each cut's seed and replay |
| **What was opened of a running turn** (`stage_view_memory.js`, in `session_view.js`) | per session, for this tab: the cloud open, the steps opened in it, the working set's reader on an item; a Map of at most 20 sessions, nothing stored or sent (the peek isn't kept: it closes with its popover) | `session_view.js leaveSession`, from `session_sync.js select` and from `forgetSession` itself for the session it drew last (so the start page, `clearSelection`, keeps it too) before its reset (`captureView`); dropped by `endTurnView` | `renderSessionView`, once the read is drawn: put back (`applyView`) only when the read's running turn (`current_turn.turn_id`) is the one saved; taken either way |
| **A model pick's lines** (`model_switch.js`, the module's own `picked`) | the `/model` lines a picked switch registered, per session id — page-wide: registering one session's pick drops the other sessions' lines (the page shows one session's pick at a time) | `registerPick` (start_page.js `pickForSession`, before the `/model` goes; `pickReply` adds a question's `--yes` line when the confirm comes back) | the open session's `command_ran` / `command_queued` (stream_handlers.js) ask `pickReply`: a registered line's bubble is skipped once its switch lands (the mark is the trace); an error or busy draws it as typed |
| **The drafts** (`drafts.js`; app.js `drafts`) | the composer's `{text, chips}` per session window (`""` the start page): `#prompt` and the mount's chips are the one on view, a view `forgetSession` swaps | through it only, by the draft's key (the lint block `samagotchi/prompt-writes`): see The drafts | `show(key)` paints the box; a write to the key on view writes the box |
| **localStorage** (`storage.js` `readStored`/`writeStored`, guarded) | per-browser choices only; a session's view settings per session (`session_prefs.js`) | the module that owns the choice | read at start, a session's view settings again when its view is drawn (see Storage keys) |
| **SSE** | see Streams | the server | events go into the DOM directly (a participant's through `participant_main.js wrapHandlers` first) |

**The notes rows and the run line** (`agent_runs.js`, the one owner; the notes' words are `quiet_notes.js`'s): the
prompt and answer start open; background items start closed, including a context note that opens a turn, so a phone
shows the conversation without the background under it. Three levels of the same content (the design: the
fold-levels mock-up,
https://claude.ai/artifact/6Pe1GXxBX4qMmdUsZH2FEp): a segment in a shared line, a row, the full text.
- A delegate report and a peer's answer in `#history`, finished and keyed (`answer_fold.js answerKey`; a live merged
  report has none until a reload: it stays open with no row and ends a run), get a row before their bubble
  (`agent_rows.js` draws it; `.answer-fold.agent-row`), closed by default, opened by hand kept in the fold store's
  `open` list (Storage keys); a tap opens or closes it, its height animated unless the viewer prefers no motion.
- A closed turn opening (one the owner didn't type: How each kind starts) is a report's kind (`agent_rows.js
  REPORTS`, `answer_fold.js REPORTS`; `answer_fold.js PROMPTS` leaves it): a user bubble with `data-agent` (the wire
  name stays `agent`; it means "not typed by the owner"): an agent's (`chi send`, client `agent:<name>`), another
  session's `ask_session` question, a schedule's, a child brief (`delegate:`), a plugin's, `chi send`'s and the
  desktop helper's (`cli:send`). The owner's words another session passed on (`forward:<id8>`, label "forwarded
  ab12cd34") are not one: they start open. The server decides it once, by the opening's saved `client_id`
  (`Speaker.closed_sender?`, from `ClientId.closed?`, the `closed` column of `ClientId::ROWS`; never by a saved
  `source`): a reload's item carries `agent: true` (`MessageDisplay`, an unmerged opening with a turn id), a live
  `turn_started` the same (`Engine::ParticipantsPart#agent_fields`, kept by `TurnAccumulator` for the replay and the
  join), stamped by `bubbles.js applyPromptOps` before its turn id, so a queued bubble that starts never gets a
  prompt's row first. `TurnCheckpoint#begin_turn` saves the `client_id` too, so a kill before the first boundary
  keeps it closed. Its row is "‹origin label› · ‹first line› · N lines" (`opening_words.js openingLine`: its first
  line as sent, a quote line or a code fence skipped, none left the origin label alone; no delegate report header
  strip, no `child <id6>` name; "Show the message"), its key `<turn id>:prompt`. In a run line one opening is the
  segment "‹origin label›: ‹first line›" (`seg-said`: its words give way first at a narrow width), several "N
  messages" ("N reports" when all are delegate reports). A report or an opening of one short line (`opening_words.js
  takesRow`: one line, at most 160 characters) takes no row: it shows as it is and ends a run. A merged line
  (`data-source="agent:…"`, no turn id), an opening saved without a `client_id` and an older worker's live opening (no
  mark: a restart) look as before.
- A run is those items and the quiet items (`QUIET`: a `.bubble.hook-notice` but the empty-answer line, a
  `.bubble.note` unless it is a `.peer-answer` (including a wake's opening `.turn-start`), so objectives lines too, and a
  `.bubble.steer-row`) side by side among `#history`'s children; the `.turn-timing` line and an objectives line after
  a block (`.obj-moves`, `.obj-nomove`: they stay on view) pass through it, anything
  else ends it (a typed prompt, an answer, a card, a time divider, another fold's row). A run of quiet items only gets
  the notes row: `<button class="quiet-notes">` before its first item, "▸ 3 notes · names ⚠ 1", closed, its items
  `.quiet-hidden`. A run of one report or one peer answer only keeps its row. Anything else gets the run line: a
  `<div class="quiet-notes agent-line">` of segment buttons (`.qn-seg`, `data-seg`: `report`, `peer:<name>`, `calls`,
  `notes`), `segments`' words ("N reports", "<peer>: <verdict>", "<peer> answered" with no verdict, "<peer> ×N" for
  several, "N calls", "N notes" with its "⚠ N"), in the mock-up's order (reports, peers, calls, notes; the owner: order
  doesn't matter). The kinds are one table (`KINDS`: per kind its selector, whether one takes part, its segment key and
  words, and whether its row under the line is a row of its own, a note's compact row or the item itself); the same
  table feeds the runs, the segments, the jump's reveal and the observer. One
  segment is open at a time (the line's `data-open`): its rows show under the line (`.in-line`, indented), each closed
  or open as its bubble is. Under a line every row is the mock-up's compact panel row (`.answer-fold.compact`): a peer
  answer's, a report's (`.report-row`: "child <id6>", its first line, its length; alone it is Build 1's `.report` row
  again, `agent_rows.js drawAgentRow` with `inLine`) and one per note (`.note-row`: its name and text, `noteRowWords`;
  a tap shows the note under it, never stored). A settle redraws an item's row only when its open state, its place in
  a line or its text (the observer's) changed. The line is `role="group"` ("agent run"); a tap on a segment that hides
  the focused row moves the focus to that segment. A segment is per peer by the name it shows (`peerName`). One line at every width: CSS shrinks the notes segment first,
  then the calls', then the reports', then the peers', strictly: their `flex-shrink` is 1e15, 1e10, 1e5 and 1, so a
  higher rank gives up nothing (under 1/64 px) until the ranks below are at their padding (a proportional ladder cut
  every segment a little); on a phone the line is 44px tall, a segment's tap area is, and a segment's side padding is
  6px so the mock-up's "1 report · Claude: changes · 2 calls · 2 notes" fits at 390 px.
- A finished turn's steps block (`STEPS`: `.turn-work.done[data-end="completed"]`, with a call in its `data-calls`,
  which `turn_block.js turnEnded` stamps live and on a reload, so no label parses the summary's words) in a run that
  holds a report or a peer answer is the segment "N calls" (the calls of the run's blocks on view summed: one a
  folded Revise version hides doesn't count). Under the line the block is its own row (`.in-line`, indented): today's
  block, open or closed as it was last left, its summary line with the working set's footprint and its count, a tap
  on it opens or closes the steps. So a footprint in a line is one tap deeper (the owner; [working-set.md](working-set.md)).
  A block alone, or beside notes or a steer row only (a typed turn: owner decision (b)), keeps today's look and cuts
  the notes into a notes row on each side; a cancelled or failed block ends a run and stays visible. A running block
  stays out: the stage's joins at the hand-off; one opened in the history mid-turn (`stage_asking.js openTurn`, its
  `data-opened-turn`) is done at its turn's end but joins only when `stage_handoff.js` drops that mark, the hand-off
  that comes after the end. A block without `data-calls` stays out.
- A run inside a superseded Revise version folded to its stub (`revise_stack.js`: every item `.stack-hidden`): its
  line or notes row is hidden with them (`.quiet-hidden`; a segment that had the focus gives it to the stub), and back
  when the stub opens (a jump into it opens the stub first). `revise_stack.js`'s divider walk passes over it as over a
  folded item.
- A notes row that a report or a peer answer joins becomes the line (a button becomes a div): its open state goes to
  the notes segment, and its focus.
- Never stored: a reload draws every line and notes row closed; a row opened by hand inside a line shows open once its
  segment is.
Every row and line is a sibling tied to its first item (WeakMaps), not a wrapper: the bubbles stay direct children of
`#history`, where every walker (`turn_range.js`, `cards_place.js`, the stage's hand-off, the reload check) and the
other observers expect them; the line has the notes row's class and the item rows `answer_fold.js`'s, so what passes
over those passes over them (`revise_stack.js historyTurns`, `history_shape.js childItems`, `bubbles.js showRecap`'s
walk, `cards_place.js afterTurnEnd`). A row or line something was placed after goes back before its item and keeps its
state. A hidden item's arrival (`ts-arrive`) plays on its row or line. Its one observer watches `#history` (children,
and class or key changes on them that aren't its own), and a settle writes only what changed (the copy, answer-fold,
Revise and objectives observers see class and subtree writes). `history_reveal.js revealInHistory` opens a line's
segment over a jump's target (`agent_runs.js revealRun`) before a notes row's (`quiet_notes.js revealQuiet`).
A between-turn notice is placed after its turn, not below the next divider (`cards_place.js afterTurnEnd`). A
between-turn card is not: live it sits where it arrived, after a reload just before the next turn's opening
(`placeSnapshotCards`), so a card that came before a run lands inside it on a reload and the one line live draws is
two there (measured: "1 report · Claude ×2 · 3 notes ⚠ 1" live, "Claude ×2 · 2 notes" and "1 report · 1 note ⚠ 1"
after a reload; the row order drifted the same way before the line).

**How each kind starts** (`history_levels.js`; the e2e fixture checks every direct child of `#history` against
`LEVELS`). The rule: an item starts open only when the owner typed it in a chi screen (chi web, the chi terminal, a
participant in their tab) or chi wrote it for the owner (answers, questions, warnings, stops, failures). Everything
else starts closed as one row, "‹sender› · ‹first line› · N lines"; a closed item of one short line gets no row (it
is as short as one). For a turn's opening the sender decides, once, on the server: `ClientId.closed?` (the `closed`
column of `ClientId::ROWS`, by default `!human`), never a DOM default.

| Sender (`ClientId`) | Its opening |
|---|---|
| `web:*` (a tab; also `web:restart`, `web:create`, `web:unnamed`: a script's or a thin client's `/ask`), `tui:<pid>` (attached `chi -p` too), `participant:` | open |
| `spawn:first` (`chi send --new`'s first prompt, the helper's New session), `card:answer`, none (an older chi's, a one-shot's) | open |
| `cli:send` (terminal `chi send` and the desktop helper: one id, so both) | closed |
| `agent:`, `session:`, `delegate:`, `system:schedule:`, `plugin`, `cli:answer`, `cli:restart`, `relay:`, an id chi doesn't know | closed |
| `child:`, `context:`, `peer:`, `task:`, `switch:`, `system:reminder` | closed, but they run as continue turns: no opening bubble (their notes and reports are `quiet`/`row`) |

A new sender in `ClientId::ROWS` chooses: `spec/client_id_spec.rb` lists every row. chi's answer to a turn a closed
sender opened stays open (it is for the owner). A line sent into a running turn stays open whoever sent it (the
`open` row; closing other senders' lines is skipped for now: live and reload would need the same key).

| Level | What | Why |
|---|---|---|
| `quiet` | Notes, hook notices, objectives entries and nudges | Background items fold into their shared row. |
| `row` | Delegate reports, closed openings (`data-agent`) and peer answers | Not typed by the owner: one closed row each; a short one-line report or opening just shows (a peer answer keeps its row: it carries the verdict). |
| `long` | chi's answers and the prompts the owner typed | They start open; long text gets its own fold row. |
| `own` | Steps, thinking, recaps, questions/approvals, continue cards and plugin cards | Each has its own disclosure or toggle. |
| `open` | Steered or sourced user lines; commands; turn-end lines; warnings; empty answers; model marks; live reason bubbles; hints; Verify verdicts | Written for the owner, or lines sent into a running turn (left open). |
| `structure` | Timing and time dividers, Revise rows/stubs, fold rows/lines, question slots and objective move lines | These are structure, not conversation messages. |

`levelOf` takes the first matching row: `long` stays before `open` (the owner's steered line matches both). A new
kind of item: add its row to `history_levels.js`; the e2e census fails until you do.

The objectives' strip keeps the list in its own closure (`objectives_strip.js`, seeded by `renderSessionView`, reset by
`forgetSession`, updated by `objectives_updated`): [objectives.md](objectives.md#the-page).

The start page's own choices (the model, the ⚙ panel, the 🧰 list) live in `start_page.js`'s closure, never in
`store.current`. A fresh chain link's picker reads both.

**The start page's commands** (`start_commands.js`, from the owner's `<body>` data: `Web::StartCommands`, no request).
With no session `store.current.commands` is empty, so the page has its own two lists. `core`, the names of chi's own commands,
only words the answer to a lone `/word`. `offered` is the `/` list there: the few good as a first line. The rule for one: with
words after it, it sets up the session or starts its work, and the start page has no control for it (so no `/model`,
`/thinking`, `/toolkit`; typed, they work). Core's are `SessionCommandCatalog.start_commands`, a bundle's its manifest's
`start_commands:` ([plugins.md](../plugins.md#start-commands)). A pick, and Enter on a full name, writes `/cap ` and waits for
the words. A lone `/word` makes no session: `commands.js startPageReplyOrHint` says what it needs, that it runs in a session,
or that the page can't tell; an offered one stays in the box as `/cap ` (`offeredDraft`). Never hand `offered` to `routeComposerLine` as `commands`: a lone known word would make a session.

**The model picker's three uses** (`model_picker.js`, one instance in `start_page.js`): the start page's (`#modelPick`,
the new session's model), a fresh chain link's (`#modelPick` in the session, `model_switch.js freshLinkPick`;
on a phone `body.fresh-link` puts the controls in a row under the text, and its toggle fits the box again), and any
session's from the info bar's model name (`openForSession`: the list opens above the composer, its opener the name,
held by selector since lit redraws it; `body.model-switch` shows the panel in a session that isn't a fresh link, and the
picker's close clears it). One rule says where a control may run `/model` (`model_switch.js modelSwitchable`: not
while a turn runs, not a terminal's, not archived, not a continued link, the list in); `info_bar_model.js sessionBar`
reads it into `bar.model.switchable` (the name is then a `<button data-model-switch>`, the same class and place, an
inset ring so the row's box holds; `bar_fold.js foldSignature` counts it), and `syncModelPick` closes a list opened
from the bar once it turns false. ⋯'s Model row is then the action (`more_sheet.js` `go: "model"`). A pick in a session
registers its line first (`model_switch.js registerPick`), so this tab's `command_ran` of its applied `--yes` draws no
bubble and removes the warning block (D9 B of the plan: the `/model` mark, `model_mark.js`, is the trace); only with a
worker that has `model_mark`. A typed `/model` is never registered. The mark is a `.bubble.hook-notice.model-mark` (a
quiet centred divider, `bubbles.js hookNoticeTemplate`), the same live and after a reload, never a quiet item
(`quiet_notes.js QUIET` leaves it out). A failed `/model`'s notice (level `warn`) is the same divider with the `warn`
class: its text in `--warn-text`.

**A shell command's bubble** (`command_running.js` has its words): `command_started` draws a `!cmd` as
`.bubble.command.running`, `command_ran` ends it. Its output is a saved message, so after a re-read that worked the page
never adds a bubble for it (`session_sync.js resync` answers true once drawn); without one the running bubble is filled
in place. Bubbles are found by `command_id`, never by the line: the saved message draws `! ls` as `!ls`. A running one
sits in the stage's queued slot (`stage_model.js QUEUED_ROWS`) when it starts before the stage let its turn go. Its
Stop (`command_stop.js`) posts that id to `…/command/stop` and stays off once tapped; the `command_ran` redraws the bubble.

**A typed command's answer shows from its top** (`typed_answer.js`): a command bubble of this tab's own (`own` isn't
false, no snapshot's `replayed`), placed (`addCommandBubble`) or filled in place (`stream_handlers.js fillCommand`), is
scrolled into view as little as shows it, never past its first line: in the stage's rows and the stage's scroll always, in
the history only for a reader at its end or at the last typed answer. It is marked `data-typed`: when it is the last piece
of a hand-off, the history's follow stops at its top (`followEnd`). Every other bubble keeps the plain follow, also
another client's command filled in place (`followFill`): a reader at the end of its box (the history, or the stage's rows)
stays at the end, one scrolled up isn't moved.

**A cache confirm's warning block** (`confirm_block.js`): this tab's own `command_ran` with a `confirm` that has the
worker's `title`/`body`/`button` is drawn by `commands.js drawCommandBubble` as a `.bubble.command.cache-confirm`, so the
kept-bubble walkers (`keptCommandBubbles`, `restoreCommandBubbles`, `historyAnchors`) find it as any command bubble;
its one button keeps `data-confirm-line`, so app.js's delegated Apply sends it. Colours: `--warn-bg`/`--warn-border`,
the title `--warn-bright`, the body `--warn-text`, the button `--warn-solid` on `--on-warn-solid` (9.99:1 dark,
8.21:1 light) with a `--warn-solid-edge` ring.

## The session store

`session_store.js` holds the open session's state; `session_fields.js` says what each field is. **Every write goes
through the store**, never `current.X = …`:

- `store.update({selected?, current?: {field: value}, sessions?})`: `current`'s fields are written into the same
  object (it is replaced only by a session switch); `sessions` is always a new array (one changed in place isn't
  seen).
- `store.setStatus(value, source, {streaming})`: the one way `status` changes (below).
- `store.replaceCurrent(state)`: `forgetSession` only; always a new object, so a stale async writer still holding the
  old one writes there alone.
- `store.batch(fn)`, `store.touch(name)`, `store.on(name, fn)`: the redraws (below).

The ESLint block `samagotchi/session-writes` (eslint.config.js) enforces it in the nine modules that hold the state
(app.js, `stream_handlers.js`, `send_turn.js`, `session_actions.js`, `start_page.js`, `working_set_view.js`,
`owner_verify.js`, `session_sync.js`, `session_view.js`): an
assignment, `++`, `delete` or `Object.assign` into `current`, `store.current` or `state()` is an error
(`spec/web/public/lint_session_writes.test.js` runs it on a sample). An alias (`const st = state(); st.x = …`) isn't
caught: don't write through one.

**One writer of the message box**: `drafts.js` (The drafts, below) is the only module that writes `#prompt`'s value,
and the mounted composer's chips go through it too. The ESLint block `samagotchi/prompt-writes` flags an assignment to
the box's value by the names the page gives it (`promptEl.value`, `prompt.value`, `composer.el.value`) in every public
module but `drafts.js`, and `samagotchi/prompt-writes-app` a `composer.setChips(…)` call in app.js (the drafts get the
mount itself). A later block's `no-restricted-syntax` replaces an earlier one's, so the nine session-writes modules
carry both lists in their one block, and app.js all three in its own
(`spec/web/public/lint_prompt_writes.test.js` lints samples by file path through the whole config, and every real
module). Name-based: an alias of the box, or a chip list the mount changes in place (paste, ×), isn't caught.

**Read `store.current` fresh after every await.** A `const cur = store.current` held across an await pins the object
from before it, which a session switch (`forgetSession`) may have replaced: app.js's `mergeTurnTiming` and
`refreshTimingFromSession`, `session_view.js`'s `readTurnEnd` and `session_sync.js`'s `resync` read it again after each await. Keep `store.sessions`
reads fresh too.

### Fields and their redraws

`session_fields.js FIELDS` has one entry per `emptySessionState` key: its payload source (a partial re-read takes a
field only when the payload carries it: `session_payload.js` reads its sources from here), its hub card source
(`fieldsFromCard`: owner, workerVersion, workerFeatures, bridgeUp; never status), its redraws (store `ORDER` names)
and its writers. A new field starts in `emptySessionState` and gets an entry (its spec checks both).
The model ref is `model`; its owner-facing alias is `modelAlias`. A full show reads both from the session, and
`command_ran` patches both from `model_name` and `model_alias` (an older event without `model_alias` clears the alias
so the ref is shown). The info bar puts the alias first and keeps the ref in its title. Participant views never
receive this owner-only model label.

A source's `undefined` means "this payload doesn't say", never "none": `promptParts` (the show's `prompt_parts`)
is the case to copy. A turn end's `?tail=1` re-read from an older live worker leaves the key out, so the page keeps
the parts it has; only a list (`[]` too) replaces them. `ctxTokens` is the context's token count next to `ctxPct`
(the working set's "in chi's head now · ~X of Y" and its Conversation row): from the same data (`ctx_tokens.js
ctxTokensOf`: a `context_status`'s `usage.estimated_used_tokens`, a chunk's `counts.total_tokens`), cleared where
`ctxPct` is (`usage: null`); on load `loadedCtxTokens` turns the live worker's % back into tokens (against the
window, or the smaller budget), else the saved `timing.context.used_tokens`. It changes with almost every chunk, so it
has a redraw of its own, `workingSetTokens` (with `ctxWindow`, the line's "of Y"): `workingSet.tokensChanged()` draws
the open list only when the text it shows of them changes (the head line, the Conversation row's tokens).

A changed value (`!==`) marks its field's redraws; `sessions` marks `lists` and `infoBar` (the bar reads the list:
the chain's ← → links, the children chip, the archived button, the card's title, the fresh link's picker); `selected`
marks `paintActive`, `composer` and `infoBar`; `touch(name)` marks one redraw for an input the store doesn't hold
(the clock, versions, the stream, `liveTurn.running`). They run synchronously, once each, at the end of the outermost
`batch()` (at once for a bare write), in one `ORDER`: `lists`, `paintActive`, the open panels (`settingsPanel`,
`workingSetStrategy`, `workingSet`, `workingSetTokens`), `featureGates`, `composer`, `blocks` (a bundle brought in: its waiting blocks draw), `infoBar`. `lists` comes before
the bar because `updateSessionTitle` reads the strip's active card; `composer` before the bar as `setTurnRunning`
runs them. Not a rAF (a background tab runs none, and the title badge tests run there; the e2e per-frame checks would
see the composer move a frame late) and not a microtask (code that reads the page right after a write would see it
stale).

**The redraws are registered, not called.** app.js registers each name once (`store.on`, at the bottom, once every
piece a redraw calls exists): `lists` → `lists.render()`, `paintActive` → `lists.paintActive()`, `settingsPanel` →
`settingsControl.refresh()`, `workingSetStrategy` → `workingSet.strategyChanged()`, `workingSet` →
`workingSet.sessionChanged()`, `workingSetTokens` → `workingSet.tokensChanged()`, `featureGates` (below), `composer` →
`composerMode.update()` (`composer_mode.js`), `infoBar` → `updateInfoBar()`. A writer writes and stops there: no `updateInfoBar()` after
a store write. A value written unchanged redraws nothing (a chunk with the same ctx %).

An input the store doesn't hold calls `store.touch(name)` where it changes: `infoBar` for the clock (liveTurn's
`onTick`), the versions and the sessions restarting (`version_notices.js` `notice`, `restart`), the stream (`session_sync.js` `startStream`, `workerGone`), the working
set's and the participants' `onChange`, the continue in-flight set
(`session_actions.js`); `composer` and `infoBar` for `liveTurn.running` (`setTurnRunning`, with `settingsPanel`:
the open ⚙ panel's running-turn note) and at the end of `renderSessionView` (a whole view drawn). Left as they are,
on purpose: `composer_mode.js`'s phone-width listener calls its `update()` (the bar doesn't read it),
`strip_hidden.js`'s apply and `applyView` call `updateSessionTitle()`, and `session_sync.js`'s `closeStream`/`restart`
(the stream handlers' `stream.restart`) drop the stream handle without a redraw (a resync or a workerGone follows).

A function that writes more than once batches its synchronous part, so each redraw runs once: `select` (before its
`await resync()`), `clearSelection`, the hub's `snapshot` and `session` events, `workerGone`, `setTurnRunning`,
`turn_started` (inside `keepFollowing`, so the composer and the bar redraw before its scroll), `readTurnEnd` (after
its timing merge), `setUsedMemories`, and `renderSessionView`'s field write only: the replay's own
`setTurnRunning` redraws where they run, before `turnDom.flush()`. A stream handler writes one patch.

`batch(fn)`:
- `fn` is synchronous: one that returns a promise is refused (`console.error`, the redraws run at once). Batch an
  async function's synchronous parts only, never across an await.
- The redraws run in `finally`, also when `fn` throws (the page shows what was written), then `fn`'s error is
  rethrown; a redraw error meanwhile goes to `console.error`. A throw never leaves the store inside a batch.
- During a flush, a write, a touch or a batch's end only enqueues: the next pass runs it, after the current pass's
  `ORDER`. Passes stop at 3 (`console.error` names the redraw). A redraw that throws doesn't stop the others; its
  error is thrown after the flush.

### `status`

Six writers, each with its rule, all through `setStatus(value, source)` (`session_fields.js statusWrite`):

| source | writer | applies | the open session's card |
|---|---|---|---|
| `payload` | `renderSessionView` | always | left alone |
| `hub` | `followSelectedSession` | only while the stream isn't live | left alone (the card came from the hub) |
| `stream` | `setLiveStatus` (`turn_*`, `workerGone`'s idle) | always | `withLiveStatus`: status, owner, `updated_at` |
| `turnEnd` | `readTurnEnd`, the turn_canceled re-read (`refreshTimingFromSession`) | when the payload carries one (the caller skips it otherwise), and **not while a turn runs**: a re-read that lands after the next queued turn's `turn_started` doesn't write its stored "idle" over "running" (the test `mergeTurnTiming` keeps `activeTurn` by) | left alone: `readTurnEnd` writes its card itself after its timing merge, with `used_memory_names` |
| `stop` | `session_actions.js stoppedWorker` | always | left alone (`workerGone`'s `withoutWorker` changes it) |

`setStatus` answers whether it replaced the card; the new list redraws the lists and the bar by itself.

### Feature gates

A page action the open session's worker must support (its sidecar features and a live bridge) is a gate in
`feature_gates.js`, registered as the store's `featureGates` redraw: `{name, unavailable(current), redraw}`. It runs
when a field it reads changes (`workerFeatures`, `bridgeUp`), and a gate's `redraw` only when its answer flipped: a
restart's hub event that brings the feature enables it, the worker going (`workerGone`'s `bridgeUp = false`) says
it's unavailable. `forgetSession` and `renderSessionView` draw the history with the answer already, so they `prime()`
the gates in the batch of their write, and nothing fires. Today three gates: `verify` (Verify fresh on a verdict's
card, `redrawFresh`), `revise` (the answers' Revise buttons and the composer's Revising chip, `redrawRevise`) and
`objectivesTrack` (the objectives' Where are we?, in the list and on the no-move line, `objectives.redraw`).
All refuse only a live worker without the feature — `workerPredates(features, up, feature)` in
`worker_features.js`, the rule both gates share: a worker that isn't up is woken by the send as a new one, which
has it. A new action that needs a worker feature is one more entry.

### Exceptions

- **Writers in place (D8)**, named in `FIELDS`: live_timing.js sets `timing().activeTurn` (the running turn's own
  clock; `mergeTurnTiming` keeps it), and verdict_fresh.js `startFresh` pushes onto `fresh.running`, which is
  `store.current.verifyFresh`.
- **Events, not state (D9)**: these stay direct calls next to their write: a `/model`'s picker sync
  (`syncModelPick`), a picked switch's lines (`model_switch.js pickReply`, in the `command_ran` and `command_queued`
  handlers), the working set's `commandRan`, the context chips on a note, the participants reload, a
  verdict's own `renderFresh`. (The working set's `strategyChanged` and the Verify gate's `redrawFresh` follow
  fields: they are registered redraws.)

A partial re-read of the open session (a `?tail`/`?recent` read) goes through **`applySessionPayload(data,
{fields})`** in app.js (`session_payload.js sessionFieldsFrom`): the named fields read as a full load reads them, a
field whose source the payload doesn't carry left alone; its status goes through `setStatus(…, "turnEnd")`. Their
redraws follow. Never copy payload keys into `store.current` by hand.

The redraws, by their store names:
- `infoBar` (`updateInfoBar()`): the session bar's buttons and info line (`info_bar_model.js sessionBar` →
  `info_bar.js`), the schedule notice under it (`#scheduleNotice`, from the open card's `schedule_marks` in
  `store.sessions`, words in `schedule_marks.js`; a schedule's name — its title in quotes, else its short id — from
  `schedule_name.js`, shared with the Stop sheet's schedules' line; its Start is `version_notices.js`'s), the annotate bar, the fold controls, `updateSessionTitle()` and the fresh link's picker. Cheap: it
  runs on most writes and every clock tick.
- `composer` (`composer_mode.js` `update()`): the composer's placeholder, buttons and delivery line (selected, running,
  owner).
- `settingsPanel` (`settingsControl.refresh()`): the ⚙ chip's **open panel** (`settings_chip.js`; the chip itself is
  drawn by the bar), on `thinking`, `reasoningHistory` and `llmContext`; `workingSetStrategy`: the working set's open
  list.
- `lists` / `paintActive` (`lists.render()` / `lists.paintActive()`): the strip and the all view from
  `store.sessions`.
- `featureGates`: the gates above.

`forgetSession()` (`session_view.js`) is the one reset: `select` and `clearSelection` both call it, so anything per-session that isn't
in `store.current` (capabilities, the markdown warning and tip, the init row, the Verify claim, the armed Revise,
the running turn's DOM) is cleared there, and the feature gates are primed for the empty session. A new per-session holder
(an armed composer anchor like the Verify claim or the Revise) goes into it. The composer's draft is swapped there,
not cleared (`drafts.show`: The drafts). The armed Verify claim is
`owner_verify.js`'s holder (`anchor()`, `set(a)`, `clear(a?)`: `clear(a)` lets go only of `a`). The armed Revise
(`pendingReviseAnchor`) is set only through `setReviseAnchor`, which redraws its chip and the Revise buttons (a
redraw only it feeds, not a store field).

## The viewer

Who looks at the main page and what they may do there is the **viewer** (`viewer.js`), chi web's `Web::Viewer`
(`lib/samagotchi/web/viewer.rb`: `Viewer.for(principal)` is the one place that decides it; the owner gets every
capability). Its `can` is the principal's privileges a page reads ([Privileges](#privileges)). chi web stamps it on `<body>` (`data-viewer-kind`, `data-viewer-can`: the names, space-separated;
`App#index_data_attributes`), and the owner's session show carries it as `viewer` next to `capabilities`. app.js
makes one `viewer` from the body at boot; `setCapabilities` passes a show's `viewer` to `viewer.update` (it narrows
the stamp, never widens it: the boot's controls were made from the stamp) and `forgetSession`'s
`setCapabilities(null, null)` resets it to the stamp. A page with no stamp may do nothing. It is not the show's
`capabilities` (what the page renders: markdown display, the editor) nor `refEditor()` (where a ref opens: the
editor and its URL, refs.js's actions): those two are per request.

**The null-control rule.** An owner-only control or call goes through `viewer.can(name)` where it is made, never at
each use: a control the viewer may not use is not created and not wired (`const x = viewer.can("…") ? createX(…) :
null`, then `x?.…` where it is read; a module's hook passed as `null`, as `stage_view.js onCancel`,
`working_set_view.js sendLine`, `composer_mount.js loadHistory`), and its static element in `index.html` stays hidden
(`viewer.control(el, name)` / `controls(els, name)`: the element when allowed, else hidden, marked `data-withheld`
and `null`; index.html's `[data-withheld]{display:none!important}` beats an element's own `display` rule, which a
bare `hidden` does not). A module the
page reads everywhere takes a flag instead (`question_cards.js answers`, and `block_host.js renderers`). No scattered `if (owner)`, and no 403 tolerated as a way of gating. The
gates are boot-time: a show's narrower `viewer` changes what `viewer.can` answers later, not the controls made.

| Capability | Controls | Calls |
|---|---|---|
| `sessions` | `#newBtn`, `#scope` (and `project_picker.js`), `#topStrip`, `#stripStatus`, `#stripGrip` (`strip_hidden.js`), All sessions (`views.js canSessions`), `#infoContinueBtn` (with `session_controls`) | `refresh` (`GET /api/sessions`), `openSessionEvents` (`GET /api/events`), `/api/projects`, `POST /api/away` and presence (`away_wiring.js`: While you were away; `#away` stays hidden without it), continue → (`POST /api/sessions`) |
| `models` | `#modelPick` (never shown without the list) | `startPage.loadModels` (`GET /api/models`) |
| `prompt_history` | ↑/↓ over the prompt history | `GET /api/history` (`loadHistory`) |
| `push` | `#notifyBtn` (`notifications.js` not made; the tab title is set directly) | `/api/push*`, presence (when `sessions` hasn't made it already), the second `/api/events` stream |
| `context` | the context chips (`context_chips.js`), and the bundles' `session_bar` panels its read carries (`plugin_panel.js`: the Participants chip too, the participants bundle's view panel, whose panel asks `POST …/command` held: `view_panel.js`) | `…/context*` |
| `working_set` | the stage's working set (`working_set_view.js`) | `GET …/working_set` |
| `working_set_items` | the list rows' `▸` peek, the reader over the stage, a tool row's `timeline`, the ref menu's "What chi has" (`ws_reader.js createWorkingSetPreview`: not made without it, so `working_set_view.js` gets `peek: null`, `ws_way_in.js` stays off, `installRefClicks` gets `whatChiHas: null`) | `GET …/working_set/item` (on a tap only) |
| `participants_admin` | the participants' names for the author badges and Copy link's participant target (`participants_feed.js`: `load`, `reload`, `claimTarget`) | `GET …/participants` |
| `rename` | `#titleRenameBtn` | (`/title` goes as a session command) |
| `images` | `#attachBtn`, `#attachInput`; paste and drop toast `IMAGES_NOT_HERE` | `POST …/images` |
| `session_controls` | `#infoContinueBtn` (with `sessions`), `#infoArchiveBtn`, `#infoStopBtn`, `#infoDeleteBtn`, `#infoMoreBtn` (the ⋯ sheet), the ⚙ chip and panel, the `/` list, the stage's task stop, the working set's drop/undrop, the worker badge's Restart and the schedule notice's Start (`sessionBar canRestart`; the badge and the notice are drawn from the hub's data, `sessions`) | `POST …/command` (`composer.js`: without it a `/` or `!` line goes as a turn, and the worker decides), `…/stop`, `…/holds*`, `…/tasks/:id/stop`, `…/reload_check`, `…/restart`; `GET …/stats` (a typed `/stats`: `stats_command.js`; without it the page's own words, nothing read) |
| `revise` | the answers' Revise (`revise_stack.js`) | (a Revise goes with `POST …/turn`) |
| `revise_own_turn` (a participant's; the owner's through `revise`) | Revise on the answers to their own messages (`participant_revise.js`, `revise_stack.js mayRevise`); the stacks for everyone | (`POST …/turn` with `revises`, checked by chi web) |
| `answer_cards` | question, approval and continue cards (`question_cards.js`), System 1's "wrong" | `…/answer`, `…/question/dismiss`, `…/guardrails/wrong` |
| `render` | | `POST /api/render` (`markdown_place.js`: step texts, a question's kept reply) |
| `block_renderers` | a bundle's drawn blocks (the core `chi-ui` drawer stays) | `/api/block_renderers*` |
| `stop_any_turn` | the stage's Stop turn (`onCancel`) on any turn; `stop_own_turn` on the viewer's own (`canCancel`) | `POST …/cancel` |
| `steer_any_turn` | the running turn's placeholder and delivery line: a message goes in at its next step (`composerMode steers`); without it, `steer_own_turn` on the viewer's own turn and a `participant_steer` worker (`viewer_turn.js`, `delivery_line.js viewerTurn`) | |
| `send` | the composer (`#composer`, `#composeGrip`, `#deliveryLine`; `handleSendTurn` sends nothing without it) | `POST …/turn` |
| `pages` | the pages pill (`#pagesBtn`), the Pages list (`#pagesList`, `pages_list.js`), the page view (`#pageView`, `page_view.js`), the `#/p/` link handler (`page_links.js`), all made by `pages_wiring.js`; without it `#/pages` and a `#/p/…` hash are no view | `GET /api/pages` (once at boot, then when the list, All sessions or a page opens, after a Delete, on the hub's `pages` event and a reconnect's snapshot), `GET /api/pages/:name` (a page opened), `POST …/run` (Refresh), `DELETE /api/pages/:name` |

A participant's `can` (`Viewer::PARTICIPANT_CAPABILITIES`, in their show's `viewer` and on `<body>`) names
capabilities of their own (the owner holds them too, through `implies` and `send`: [Privileges](#privileges)): `send` (the composer), `stop_own_turn` (Stop turn on a turn they
started, `POST …/cancel` with its `turn_id`), `steer_own_turn` (a message during their own turn goes in at its next
step, on a worker with `participant_steer`), `revise_own_turn` (Revise on the answer to their own message),
`own_prompt_history` (↑/↓ over their own messages in this session, redacted: `GET …/prompt_history` through
`participant_history.js historyLoader`, never the owner's `/api/history`; the delivery line's "↑ history" hint takes
either); and of the owner's only `working_set` and `images`, which their routes
serve filtered: the working set's project files ([participants.md](participants.md#the-main-pages-show)); their own
uploads within their cap and quota, read back only by them ([participants.md](participants.md#participant-images)).
Their messages carry their own images as refs (thumbnails) and anyone else's as a count, which `images.js
thumbsTemplate` draws as a muted "N images" line (`.thumbs-hidden`). `stop_any_turn` / `stop_own_turn` both make the
stage's Stop turn (`onCancel`); a participant's shows on their own turn only (`stage_view.js canCancel`).

The owner's routes (`App::ROUTES` rows whose action only the owner's role holds) the page never calls without one of the above:
`/api/update*` (`version_notices.js`: `update` is no page privilege; the notices are data present, their versions come
only from the hub stream, which only `sessions` opens) and `…/restart` (the badge's Restart and the schedule notice's Start, `session_controls`);
`…/archive`, `…/unarchive`, `DELETE …/:id` (the bar's buttons, `session_controls`; the strip and the all view,
`sessions`); `POST /api/sessions` from the start page (a participant's page opens the grant's session and never the start
page); `GET …/images/:file` (a message's image refs; a
participant's messages carry refs only for their own uploads, the one image a participant's route serves them); the objectives strip's posts and the plugin cards' actions (`…/command`:
drawn only from the show's `objectives` / `cards` and their stream events, which `ParticipantView` drops). Not called
by the page at all: `/api/sessions/summaries`, `…/output`, `…/notes`, `…/wake`, `…/worker`, `…/exit`, `…/recap`,
`…/children/counts`, `…/turns/:id/records`, `/api/participants`. `viewer_boot.test.js` pins the table:
with every capability today's calls and controls, with none no owner call and no owner control, each one alone,
and a participant's (their show, the working set and their stream, nothing else).

### Privileges

A **privilege** is an action a person may take; a **role** is a named set of them. `Web::Privileges`
(`lib/samagotchi/web/privileges.rb`) is the one registry of privileges, each `{name, implies, page}`; an unregistered
name raises `Privileges::Unknown`. Holding one holds what it `implies` (`Privileges.closure`): explicit pairs, never a
naming rule. No role is registered as a privilege: `owner` and `participant` are roles (`Web::Roles`,
`lib/samagotchi/web/roles.rb`), never a name a route or a check asks for.

| Privilege | Implies | Page | Who holds it |
|---|---|---|---|
| `sessions`, `models`, `push`, `context`, `working_set_items`, `participants_admin`, `rename`, `session_controls`, `answer_cards`, `render`, `block_renderers`, `pages` | | yes | the owner |
| `stop_any_turn` | `stop_own_turn` | yes | the owner |
| `steer_any_turn` | `steer_own_turn` | yes | the owner |
| `revise` | `revise_own_turn` | yes | the owner |
| `prompt_history` | `own_prompt_history` | yes | the owner |
| `send` (no owner twin), `stop_own_turn`, `steer_own_turn`, `revise_own_turn`, `own_prompt_history`, `working_set`, `images` | | yes | the owner and a participant |
| `view_session` (open a session's page, info, show and stream; trade a link's token) | | no | the owner and a participant |
| `update` (chi's update and restarts), `mcp` (chi web as an MCP server), `ask` (a thin client's ask and its token's wait), `inspect_session` (`…/output`, `…/stats`, `…/turns/:id/records`), `peers` | | no | the owner |

| Role | Privileges |
|---|---|
| `Roles::OWNER` | every registered privilege, explicitly (`Privileges.closure` of the registry) |
| `Roles::PARTICIPANT` | `send`, `stop_own_turn`, `steer_own_turn`, `revise_own_turn`, `own_prompt_history`, `working_set`, `images`, `view_session` |

Any other principal holds none. `Principal#privileges` reads its role (`Roles.privileges(kind)`); `Principal#kind`
is otherwise only for words on screen and the grant, never an allow/deny decision. `App::ROUTES`' fourth column names
the action a route performs and `Principal#permits?(name)` checks it through `Roles.holds?` (the one check, below: a
core name against the role's set, a dotted one against `Roles::BUNDLE`); no owner-only row names an action
the participant role holds (`working_set/item` and `/part` are `working_set_items`, `/ask` is `ask`). A handler that
answers any-or-own asks the "any" privilege (`…/cancel` and `…/turn/:id/dequeue`: `stop_any_turn`, else the caller's
own turn only; `POST …/wait {token}`: `ask`). `principal_spec` freezes the rows each role reaches; `viewer_spec`
freezes a participant's `can`. `Viewer#can` is `Privileges.page_names` of the set (never a `page: false` action): the
owner's list is today's capabilities then `send` and the four own names, which change nothing on the owner's page:
the page reads each pair "any" first, `can(any) || (can(own) && turnMine())` (Stop turn, the steer, the Revise
stacks and their rule, ↑ history), so the owner never gets the narrower behaviour; `turnMine()` is data, the running
turn's `mine`, which only a participant's stream carries. `viewer_turn.js` holds these reads. `viewer_boot.test.js` sweeps every page privilege (each
one a gate row or a reason it has no boot reader), boots both lists, and flips the kind alone to the same page. The owner holding `own_prompt_history` doesn't open `GET …/prompt_history`
to them: its handler answers 403 to a principal with no grant (`ParticipantHistory`; the owner's list is
`/api/history`).

**Bundle privileges** live outside the registry: a dotted name, `<bundle>.<action>` (`Roles::BUNDLE_NAME`'s shape),
that a bundle declares — `chi.tool(privilege:)` and a panel's `visible_to:`. `Roles::BUNDLE` is the one list saying
which non-owner roles hold them: a participant holds the participants bundle's `participants.view` (its bar line);
each name is a shipped bundle's that declares it (`spec/web/roles_bundle_spec.rb`), and a name no role's list has
grants nothing: it fails closed. `Roles.holds?(role, name)` is the one check `Principal#permits?` goes through: a dotted
name is held by the owner always and by another role only when `BUNDLE[role]` lists it; any other name keeps
`Privileges.fetch`, so an unregistered core name still raises `Unknown` and a dotted name never does. A bundle may
name only `<its own name>.<action>` — checked where one is named (`Api#tool`, and the manifest's parse from the next
release on); a tool carrying one keeps its owner on a participant's pair turn ([plugins](../plugins.md#privilege-a-bundle-privilege),
[guardrails](../guardrails.md#a-participants-pair-boundary)). The registry and the frozen lists above are unchanged:
a bundle privilege is never in `Privileges::REGISTRY`, and `Viewer#can` never reads one.

## The participant's page

What is a participant's on the main page is `participant_main.js`, made by app.js only when `<body>` carries the
grant's `data-session` (`participant`, null on the owner's page) and wired in a few lines; its pure views are
`participant_bar.js`. The page decides by privileges and data present, never by `viewer.kind()` (words on screen
only; `viewer.test.js` guards it): a behaviour is `can(any) || (can(own) && turnMine())`, and the grant page's
facts (the one session, the rows, the title, the closed composer, "link ended") follow the stamp and the show's
`viewer` id. The page stays the owner's model (render once, then patch); the participant's parts only read:

- **One session.** `<body data-session>` (the grant's) is the session `selectFromHash` opens, whatever the hash
  names (an old `#s=ID` link, a claim link's `#s=…&t=…&q=…`, which `owner_claim.js` still shows); `allViewOpen` is
  never true; there is no start page.
- **Who they are** (`viewer_self.js`): set from each show's `viewer` (`setCapabilities` → `participant.shown`),
  since `<body>` names no ids. `turn_events.js isOwn` counts their client id (`participant:<grant>`, chi web's for every
  tab of theirs, and the same grant's `review:<grant>` from an older chi: `viewer_self.js isViewerClient`) as the tab's own; a `turn_started` with `mine` starts their queued bubble (`bubbles.js
  queuedOwnBubble`: no origin names its enqueued id to them). `turn_html.js userBubbleTemplate` gives their echo
  their badge and the owner's prompts the "owner" label; `participant_names.js authorBadgeText` reads their turn as
  the name alone for them (an older chi's read-only turn "· read-only").
- **The rows.** The top row: a plain logo (`.plain-brand`, not `#newBtn`), their name ("Alex · invited") and, on a
  desktop, when the link ends. The bottom row (`#participantBar`) in `#infoText`'s place, drawn by the `infoBar`
  redraw (`updateInfoBar` returns early): status, ctx %, the last speed (the turn's time while one runs), their
  spend of the cap, and on a desktop what their turns may do: the show's `panels` words (a bundle's
  `participant_bar` panels their role holds, `plugin_panel.js participantBarWords`; kept across the light re-reads,
  which carry none; none without the participants bundle). Never the owner's cost, the model, memories or a path.
- **The running turn.** `wrapHandlers` wraps `stream_handlers.js`'s handlers: `turn_started`'s author and `mine`
  decide `turnMine()`, which `viewer_turn.js` reads with `stop_own_turn` for Stop turn (`canCancel`) and with `steer_own_turn` for the delivery line (`deliveryTurn` → `delivery_line.js viewerTurn`: their own
  turn on a `participant_steer` worker takes the message at its next step, Alt+Enter queues; anyone else's queues it
  as their own turn) and the placeholder (`composer_mode.js steers`); `question_requested` / `continue_offered`
  (their `kind` alone) set the stage's waiting look (`stage_owner_wait.js`, through `stage_view.js ownerWait`), no
  card (without `answer_cards`: `wrapHandlers(…, { waits })`); a turn's end reads the show again for their usage (the light re-reads carry no viewer).
- **The closed composer** (`#participantClosed`): their cap reached (the show's `cap_reached`, or a send refused
  `cap_reached`: the show read again), a send refused `session_stopped`, or a link that ended (`token_revoked`,
  `token_expired`: a refused send's words, or `linkEnded`, `onAuthLost`'s handler, from a brief read's 401). The
  refusals show the server's `detail` as it is (`send_turn.js closesOn`); every other refusal is the toast.
- **Revise** (`participant_revise.js`): the stacks are installed for `revise_own_turn` too, so their page folds every
  stack (the owner's included); the Revise button is `installReviseStacks`' `mayRevise`, `participantMayRevise`:
  `mayReviseOwn` mirrors `ParticipantRevise` on `historyTurns`' list (their prompt's `data-author` or this tab's
  echo, an answer, no `data-verify`, and only their own turns after it), false while the composer is closed
  (`participant.closed()`; `onClosed` redraws on a flip). The gate is the `participant_revise` feature, its words
  `PARTICIPANT_REVISE_UNAVAILABLE`, the one page copy of `ParticipantMessages::REVISE_UNAVAILABLE`. A send refused
  `revise_not_own` / `revise_overtaken` is a failed line with the server's `detail`, the text and the chip kept
  (`send_turn.js`).

## The bundles' panels

A bundle's manifest `panels:` ([plugins.md](../plugins.md#panels)) reach the page as rows (`Web::PluginPanelRows`), never
from a worker: the owner's `session_bar` ones on each `GET …/context` read, which `context_chips.js` hands whole to
`onRead` (`{}` when the session closes), a participant's `participant_bar` ones on their show (`setCapabilities` →
`participant.shown(viewer, {panels})`). `plugin_panel.js` is the one module that reads them; nothing else knows a row.
A bundle that is out of the session ([bundles.md](bundles.md)) has no rows, the buttons' and chips' too: chi web asks
`SessionBundles.of(session)`, the session file, so with no worker running as well. `Engine#bring_in` ends in
`:chips_updated`, so an open page reads `GET …/context` again and they appear. Its `out_bundles`, which the show carries
too, is the store's `outBundles`: the block renderers and the unknown-command hint read it. A participant's is always `[]`.

- **Every `session_bar` panel is a chip** in `.panel-chips` (`sessionBarPanels`: `{id, text, title, heading, bundle,
  view, dot, state, rev}`; one BAR_ITEMS item, `panels`, rank 1.5: the panels fold together, after toolkit and dir
  and before every other core chip), a ⋯ row each (`go: "panel=<bundle>/<name>"`, `panelTarget`; named by the
  panel's title, the chip's words after it without a repeat of the title; `attention` from its dot and state). A
  view panel's dot is worked out from `dot_until` against now at each draw.
- **A text panel**: its own popover (`#panelPopover`, chip_popover.js' shell) with the title and the blocks as a plugin
  chip's body. A block of a kind this page doesn't know is one muted line.
- **A view panel** (`view: /command`, the chip marked `data-view`): `view_panel.js` (`#viewPanelPopover`, class
  `participants-popover` for the `.pp-*` rules) asks the command with `sendCommand(id, line, {held: true, wake:
  false})` as it opens and draws the reply with `reply_drawer.js`; a button or form asks its command held (no `wake:
  false`). Where its state lives: the open panel's row id, the line shown in place of a reply (not running, stopped,
  starting, archived, older than the bundle: Start or Restart), `visit` (bumped by each close: an answer for a closed
  panel or another session is dropped; a secret in it goes to a sticky toast with Copy), the row's `rev` as the last
  ask began (a read of `…/context` with another rev, or an answer drawn after one, asks the view once more unless the
  reply shows a secret), and the starting retries (each second, 10 times; a 503 `not_live` right after Start or
  Restart, a slow boot, retries the same). Held asks answer in any order, so each is numbered (`seq`) and only an
  answer newer than the one drawn is drawn, but for a secret, which is never dropped; a reply showing a secret is
  replaced only by the owner's own action asked after it showed (Invite another, a row's button), never by a look.
  A look the rev asked for that is refused (the worker went idle) leaves the drawn reply and its typed values: the
  owner's next action starts the session. The asks in flight count per visit. The reply and the open form are the
  drawer's (next item).
- **The reply drawer** (`reply_drawer.js`): `replyTemplate` draws a reply from its wire shape alone
  ([bridge.md](bridge.md#private-commands-the-held-road)) and knows nothing of what the rows are; `createReplyDrawer`
  keeps the little state around it: the reply drawn, which action's form is open (a row's action opens its fields in
  place; an `open: true` one is drawn open), the last error and the field it outlines (the answer's `field`), busy
  while an action is asked, and whether the secret shown was copied. An action goes back to its caller (`onAction`,
  the view panel's `perform`), whose answer is a new reply or an error; a `confirm:` asks with the browser's confirm
  first, at a form's submit too. A form's inputs are named by place (`chi-f0`, `chi-f1`…), with autocomplete off
  (`no_contact_fill.js`), and a field's `input: "email"` gives the phone its email keyboard. The page checks only
  `required` (`formValues`); each text goes as typed (trimmed), a number's too, and `Commands::Params` checks numbers
  and `max:` (in characters), its error naming the field the form outlines. The secret is a
  read-only field named by its `label` (else "Shown once") with Copy, Share… where the browser has `navigator.share`
  (`shareData`: the label as the sheet's title), and its QR code from `qr_svg` (chi web's own: `drawn_reply` keeps only
  `Plugin::Reply`'s secret keys before it adds one). The participants bundle declares the Participants panel (`share`, `view: /participants`) and the
  participant bar's line (`rules`): without that bundle no Participants chip, panel or ⋯ row, and no bar words.
- A session's open (a switch by any road) closes an open panel: `context_chips.js load` reads `{}` first, as `clear`
  does, so the last session's rows go even when the new one's are the same.
- The reads: a bundle installed or removed shows at the next context read (a session's open, a context note or a
  chip's change, `chips_updated`, which `ctx.panels` sends too; the page's focus) or the participant's next show. A
  view panel's words and rev ride the same read, which the page also does when the hub's `bridge_up` flips
  (`session_sync.js followSelectedSession`) and when a woken worker's stream opens (`followWokenWorker`).

## The cards' now line

A session card's line 2 says where the session stands when it is somewhere: `cardLines` (`lists_view.js`) puts the
summary's `now` (`Web::SessionNow`, owner only) in place of the recap or first message in each of its three branches
(an untitled card, a recap under a title, a first message under a title); `now_line.js nowLine` words it: `▸ <step>`
(`▸ working` before the first tool, or with a worker that writes no `now.json`), `? <question>`, `approve: <tool>
`<command>``, `✓ <answer's first sentence>`, `✗ failed: <kind>`, `■ canceled[: <hook>]`. With no `now` the card keeps
today's line. The line's tooltip is its whole text (a step's tool too); a phone shows one line cut with "…" (the
`.card .recap` rule). Running and waiting lines end in an age from the line's `at` (" · 12s"): it moves every second
in place (`tickNowAges` on a page-lifetime interval over the `.now-age[data-at]` of both lists and the strip's popover), never by drawing a list
again. The line comes from the hub's `session` events like the rest of the card (the worker's `now.json` read at the
next tick, ≤ 1 s); the open session's card does not take its step from its own Bridge stream (its stage shows the
live step already). A done line stays as the idle line until the next turn, over the recap. An untitled card with a now line takes its first message as its title line (cut with "…"), so the cards stay told apart; "Untitled" stays only on one without a now line.

A delegate's row in its family's list (`families_view.js familyRowsTemplate`: inline in all sessions, `#familyPop`
under a strip card) has the same line as its second one, from its own summary's `now`: `now_row.js nowRowTemplate`, in
the row's button (`.fr-now`), so a tap on it opens the session. A row with no now line stays one line: no recap or first
message in its place. The search doesn't read it. A chain's rows (`chains.js`) have none.

**The age's text is a property, not a child**: every age is `now_row.js nowAgeTemplate`, whose span binds
`.textContent=`. A tick writes `textContent`, which would remove lit's marker for a child, and the next redraw in place
(the popover's; the cards are drawn as new nodes) would throw. The popover is in body, so the interval ticks it beside
the two lists, and `createFamilyPop` ticks once after each of its draws: lit skips a text equal to the one it drew last
(each step starts at "0s") though a tick has changed it since.

## The cards' background tasks

A session whose background tasks go on while no turn runs says so, also with no worker and when it was stopped: a quiet `2 tasks` (before `live`, when there is a worker) on a card, on a
delegate's row and on a chain's row (`task_badge.js taskBadgeTemplate`), and `idle · 2` or `stopped · 2`, the status chip's
words, in their tooltips (`statusWords`). The number is the summary's `running_tasks` (`SessionRow`, from `work.json`:
[background-tasks.md](background-tasks.md#workjson)), by the chip's rule. It is a fact, not a call: no colour, the card keeps
its place, and the pill doesn't count it. The chip reads its own number (`running_wiring.js`), so the two may differ for
some seconds; with no worker, a new number on the card makes the chip read again.

## Render idioms

Three, for one job. Pick by what the piece is:

| Idiom | Where | Use it for |
|---|---|---|
| **lit `render(template, keptContainer)`** | most components (~26): the info bar, chips and their popovers, panels, the init row, the working set, `start_page.js` | anything redrawn while the user may be in it: lit keeps the nodes, so focus, typed text, an open `<details>` and a tooltip survive. **The default for new UI.** |
| **lit as a string builder**: `turn_html.js elementOf(template)`, `lists_view.js` (a fresh fragment, then `replaceChildren`) | history bubbles appended once; the session lists | a node built once and then owned by the DOM (history), or a list redrawn whole. `lists_view.js` throws away lit's diffing and binds card listeners per draw, with an `entering` tracker for its animations |
| **hand-built DOM** (`createElement`) | `question_cards.js`, `verdict_card.js`, `verdict_fresh.js` and a few small ones | older pieces; don't add new ones this way |

**A runtime CSS variable is written on the element whose rule reads it**, never on an ancestor: a write of an
inherited custom property restyles the whole subtree under it, and under `#center` or `<html>` that is a long
history's thousands of elements (a dock change cost 75 ms on the phone proxy at 300 turns). A variable on an element
with a big subtree of its own (`--dock-h` on `#history`: unregistered there it still cost 73 ms, 11 ms registered) is
also registered `inherits:false`
(`@property`, typed, its `initial-value` equal to the reader's `var()` fallback, so a browser that ignores it lays out
the same). `dock_reserve.js` is the example: `--dock-h` on `#history`, `--history-sb` on `#dock`, `--toast-bottom` on
`#toast`.

Listeners: every factory is a page-lifetime singleton, so `addEventListener` without a remove is fine; a per-render
listener lands on a fresh node. A popover goes through `chip_popover.js createChipPopover` (its own outside-click,
Esc, placement and resize); `context_chips.js` and the lists' families/chains popovers (`families_view.js
createFamilyPop`) still place their own. Every popover behaves the same (`popover_modal.js`): a modal dialog
(`modalDialog`: `aria-modal`, Tab wraps inside it), the opener's `aria-expanded` (a lit-drawn chip writes
`aria-expanded="false"` statically; the shell flips it), Esc closes it and focus goes back to the opener
(`focusBack`), and its `:hover` tints (the opener's too) sit in `@media(hover:hover)`, so a tap on a phone leaves
none behind. A phone's bottom sheet (both shells) has a veil over the page (`sheet_veil.js`): a tap outside only closes the
sheet, focus back as for Esc. Beside its chip a popover has none, and a click outside is the page's too. `model_picker.js`, `command_list.js` (listboxes: the focus stays in the input), `ref_menu.js` (a menu)
and `update_sheet.js` (a native modal `<dialog>`) aren't popovers in that sense.

**The session bar: one row** (`bar_fold.js`, `more_sheet.js`): `#infoBar` is one row at every width, and what doesn't
fit folds into ⋯. Every chip and button is an **item** of `info_bar_model.js` `BAR_ITEMS`: `{key, selector, group,
rank, phone, compact, menuOrder}`. `rank` is the desktop fold order (higher stays longer; `pinned` never folds: status,
ctx, ⋯; `menu` is never on the row: archive, delete); `phone: row` items are the only row candidates at 600 px or less
(status, ctx, speed, ⚙, ⋯); ⚙ alone has a `compact` form (its icon, the dot when the session set its own), tried before
it folds, and the phone's from the start. The status chip's word is the first that fits (`info_bar_model.js statusWord`):
offline or retrying, waiting, running, command (a `!` command runs: `runningCommand`, from the payload,
`command_started`, `command_ran` and `workerGone`), else the saved status, an idle one with its background tasks
("idle · 2": `runningTasks`, the page's own count). `status` is its CSS class, `statusText` the word when it isn't
the class. The chip is a button that opens Running now where the session has it (`running_now_model.js
runningNowOpens`: not a terminal's session, not a live worker without the `running_now` feature), else plain text; the
selector `.status` is both. `info_bar.js` draws the `.meta` as four groups (identity: id, status, ctx,
speed, clock | setup: ⚙, model, 🧰, notes, set/mem | relations | trail: folder, worker badge), each `.bar-sep` classed
by the group it precedes; `#infoActions` (continue →, stop session) and ⋯ follow, right-aligned.

The **fold** is `foldPlan` (pure): every candidate full, then while the row is wider than the bar the lowest rank on it
(all items of that rank together) goes compact, else folds; pinned items never fold (the row clips). Its widths are
measured, never read from a squeezed box: the row's children are `flex:none` and the caps (model 40ch, folder 48ch)
hold always, so a drawn chip's width is its natural one. `createBarFold` caches them per key + text; a folded item has
no box, so a text first seen while folded is measured by dropping the fold's attributes for one synchronous pass
(before paint). ⋯'s count joins the row's width once something it counts folds. The live chips (ctx, speed, clock) are
cached per key as a budget (their CSS reserve is their `min-width`): a tick within it costs a width read, no refold.
A recompute runs only when an input changes: `foldSignature(bar, buttons)` (the items present and every non-live
text: a status, `set 9 → set 10`, a delegate starting to wait), the bar's width (`ResizeObserver` on `#infoBar`), the
phone profile, a live chip past its budget, the fonts ready or a zoom (those clear the cache). A recompute it starts by
itself calls `onChange` (app.js touches `infoBar`) so ⋯ follows. Call order in `app.js updateInfoBar`: `renderInfoBar`
→ `barFold.update` → `moreSheet.update({bar, buttons, folded})`, in one task. The plan is three attributes on
`#infoBar` (lit renders into `#infoText` inside it, so they survive the redraws): `data-folded="notes toolkit dir"`,
`data-compact="settings"`, `data-empty-groups="relations"`; index.html has one `display:none` selector per key and
hides an empty group with its hairline. **A new chip needs a `BAR_ITEMS` entry and its `data-folded` selector**
(`bar_fold.test.js` checks every foldable key has one), or it can't fold.

⋯'s menu (`more_sheet.js`) is a popover above 600 px and a bottom sheet under it (`chip_popover.js`, `SHEET_MAX`; its
own resize handling switches them, so a width change doesn't close it). It holds a row only for a folded item (the id,
⚙ when folded and not compact, "Earlier links deleted" included: one word for a hand delete and a schedule's prune,
the logs say who; the info bar's chip "↩ earlier links deleted" and chains.js' rows say the same), the folded ones of speed, clock and folder on its
telemetry line (none: no line), archive and delete always, continue and stop when folded. Its dot (`moreAttention`)
and its count (`moreCount`, a desktop's, none at 0; archive and delete don't count) are from folded items alone: a chip
on the row shows its own state. One row is not a folded chip's: "Running now" (the status chip, below), always there on
a phone, where the delivery line covers the chip while the composer is in use; it isn't counted and has no dot
(`barFold.update` answers `phone` for it). Folded items stay in the DOM, display:none: a row or an action clicks the real chip or
button, so each keeps one set of handlers, confirmations and in-flight rules, and what a chip opens has no box to be
placed at, so `chip_popover.js` places it, marks `aria-expanded` and gives focus back at the page's
`[data-anchor-stand-in]` (⋯). The same goes for a chip that is `visibility:hidden`, as the
status chip under the phone's delivery line. Rows and actions draw into fixed slots, so a row that joins keeps the focus where it was.
The e2e reach an item wherever it is with `spec/e2e/support/layout.js` `clickBarItem` (the row, else ⋯'s `[data-row]`).

**Running now** (`running_now.js` the list, `running_wiring.js` its reads and Stops, `running_now_model.js` the rows and
words, `running_now_data.js` the two routes, `running_now.css`; the design: `~/.claude/plans/running-work/mockup.html`;
the contract both sides read: `spec/shared/running_now.json`): what the status chip opens, a popover at the chip, a
bottom sheet on a phone. A row per job of `GET /api/sessions/:id/running` (the turn and its step, the `!` command, the
background tasks and setup), its label and sub line the worker's, its time ticking on the page between two reads, a Stop
where the job has one, and chi's own threads behind a fold, closed at each opening. Between them, only when there are
any, the answer's `services` (a bundle's servers) in a part titled Services: the same rows with a blue dot and no Stop,
not in the list's number, the chip's count or its "Nothing is running.".
- **When it reads.** Open: at once, then 2 s after each answer. Closed, for the chip's "idle · N": once the session's
  payload is drawn, when its worker comes or goes (`store.on("infoBar")`), at a turn's end and a `!` command's, which may have moved to a
  background task, after a `/running` line with words (`stop PID`) and once a finished task's note is drawn (`observe`,
  around the stream's handlers; not a replayed event), when the page is in view again, and every 15 s while tasks run and a worker answered (with none, each read
  loads the session's file) or the last read failed. After a Stop in both. A page out of view reads nothing, nor does a session whose chip is
  plain text or a viewer without `session_controls`.
- **A failed read** is never an empty list: open, "Could not read what is running." over the last rows, their Stops off;
  closed, the count goes, and 15 s later it is read again.
- **Stop** is `POST …/running/stop {id}` for every row. A task's goes through the page's one task stopper
  (`task_stop.js`, made in `running_wiring.js`, its route passed as `post`), so the stage's "stop task" and this button
  share the confirm and the in-flight set; a turn's and a command's ask nothing. A taken stop stays "Stopping…" until
  its row leaves the list; a 409 or a 503 brings Stop back quietly, anything else with an `alert` (a toast would sit
  behind the sheet).

**The delete sheet** (`delete_sheet.js`, its words `removal_sheet_model.js`; docs/sessions.md, Deleting a session and
Session chains → Deleting a link; the design: https://claude.ai/artifact/1A3TL2kkz8a2Pv8obi4jsj): every Delete, and an
Archive the server refuses, asks in one sheet instead of the browser's `confirm()` / `alert()`. Before anything happens
it says what goes, what is stopped first and what stays, with one button that names the outcome.
- **Where.** In ⋯'s menu, Delete always takes the panel as the sheet's host (`createMoreSheet`'s `onDelete` →
  `session_actions.js deleteIn`, which answers true for any session): the panel draws the sheet in its place (a
  subview; ‹ More, `del:back`, draws the list again; a redraw keeps the subview), so no second popover opens inside
  More's click (a popover opened there would see that click as outside and close). A card's ✕ opens it at the card
  (`createDeleteSheet`, on `chip_popover.js` with `SHEET_TALL`: a bottom sheet on a phone, its buttons full width).
  Both shells keep one live host: a `host(anchor, id)` or a Delete in ⋯ makes a new one, and a flow whose host is no
  longer the live one (a ✕ on another card while the first plan was read) draws and acts on nothing.
- **What it says** comes from `GET /api/sessions/:id/delete_plan`, fetched as it opens, for every session: the
  server's own plan and refusals (`SessionChain::Delete::Preview`, the code the delete runs), so the sheet and the
  delete can't disagree. `deleteChoices(session, plan, sessions)` is the model. A session in no chain:
  `removal_sheet_model.js sessionSheetModel` → `{title, groups, button, stops, foot, tasks}`, its rows from
  `sheetGroups(link)`: **Goes** (its history; the stopped delegates of `delegates.delete`, named from the page's list
  by `format.js cardName`, else the short id; three, then `+N more`), **Stopped first** (`worker`: "Its worker (idle)"
  or "Its running turn"; the `running` tasks through `running_tasks.js tasksLine`, a delegate's with its id in front),
  **Stays** (the running delegates of `delegates.leave`, with the stopped ones under them; the tasks chi can't verify or
  read, never signalled). A chained one keeps its two choices ("this link", "the whole chain"), each with its first
  lines, then its own Stopped first / Stays lines (`choiceTail`). A refusal the plan carries (a one-turn run, a
  schedule, a continue under way) is the "Can't delete … now" view with only Close (`cantModel`); a plan that can't be
  read is the same view.
- **The button's words** (`buttonWords`): it names the running work it ends: `Stop them and delete` (`Stop it …` for
  one task), `Stop the turn and delete`; an idle worker is only a row and the button stays `Delete`; ` · N sessions`
  when the tap takes more than one session: every session it deletes, the stopped delegates too (`Delete this link · 2
  sessions` with one; the whole chain counts its links and theirs, a step past the mock-up's case 8, by the owner's word); a chain's choices say `Stop 2 tasks
  and delete this link`. While the tap runs it says `Stopping…` (tasks or a turn) or `Deleting…`.
  The sheet opens with focus on Cancel (× or ‹ More while there is none), so a stray Enter never deletes or archives.
  Closed while the tap runs, a refusal that comes after is a sticky toast (`failed` on a host no longer live).
- **The tap** sends the choice's `digest` (`expect=`) and, whenever the choice's task listing isn't empty, `stopTasks`
  with the ids of its `running` tasks (`stopTasksOptions`; `data.js` sends `stop_tasks=true&tasks=<id,id>`, `tasks=`
  when it lists only records chi can't verify, so such a session can still be deleted and nothing unnamed is stopped).
  A `409 plan_changed` and a `409 tasks_running` (a task that started since) both re-read the plan and show it with
  "What this deletes changed; check again." Any other refusal `runDeleteFlow` shows in the sheet (`refusalModel`: a
  moved delegate that can't go back offers "Stop its worker, then delete" only when the 409 says `stoppable`; it stops
  each, retries only once the stop answers `released`, and says so otherwise, never looping, one stop at a time). While
  it stops, the refusal view says `Stopping…` with the stop choice and Cancel off; if the sheet closes meanwhile, it
  goes on with the delete and puts the delete toast or a sticky `failed` refusal in a toast.
- **Archive** stays one tap and the Undo toast when nothing is in the way. Its 409 opens the same sheet
  (`session_actions.js setArchived` → `runDeleteFlow` with `archive: {refusal}`): `tasks_running` is
  `archiveSheetModel` (Hidden: it and the 409's `sessions` − 1 delegates; Stopped first: the tasks; `Stop them and
  archive`, its button sending the named ids the same way); a task that started since re-shows it with "What this
  archives changed; check again."; any other refusal is "Can't archive … now". The sheet is at the control tapped:
  ⋯ for the open session's (`toggleArchiveSelected` passes it), else the card's archive button with a box, found by
  `[data-arch="<id>"]` (app.js's wrapper passes no anchor). A 409 that comes once the shell shows another session's
sheet (opened while the archive was out) leaves that sheet and is a sticky toast (`latest.js stillOn` on the shell's
`openFor`). An unarchive that fails is a sticky toast. A batch archive
  is untouched (`archiveOne` passes nothing, and skips a session with running tasks).
After a delete, `listAfterDelete` drops the `deleted` ids and un-archives the `unarchived` ones in the store, the
selection clears when it went, and the toast (`deleteToast`) says what went, what was stopped and what stays, with
"Open" for the link that came back or a delegate left running.

**The Stop sheet** (`stop_sheet.js`; docs/sessions.md, Stopping a worker): what the Stop button asks when the open
session's worker still has things the user can stop. `session_actions.js stopOne` reads the worker's holds first
(`GET …/holds`, the schedules the stop leaves waiting beside them); with something, `createStopSheet` opens — a
bottom sheet on a phone, a popover at the button otherwise (`chip_popover.js`) — listing each kind (three named, then
`+N more`; your own moved `!` commands come first; reminders noted "they end with the session") and
the waiting schedules' one sentence (`scheduleWords`, each name from `schedule_name.js`), and offering **Stop all** (`POST …/holds/stop`, then the stop), **Stop session
only** (today's Stop exactly) or **Cancel**. Nothing to stop — or no worker to ask — is today's one tap, the confirm
saying the waiting schedules under it. A sheet never opens over a session the page has left: `stopOne` re-checks the
open one after the holds read.

## Safe areas

The owner page runs under a phone's notch, status bar and home indicator (`viewport-fit=cover`; the body is `100dvh`,
so a Safari tab's toolbar never covers the composer). index.html's `:root` names the insets once, `--safe-t/r/b/l`
(`env(safe-area-inset-*)`, 0 on a desktop), and only these read them: main's padding (16px, or the inset where it is
wider; its bottom is 16px less than `--safe-b`, since the session's card floats 16px above main's bottom; a phone's
session panel has no bottom padding and runs to the screen's bottom, its card at `--dock-bottom`, 16px or the
indicator's line), a bottom sheet's offset (`chip_popover.js place`: 8px above the indicator, or a keyboard's offset
alone), the update sheet, the toast's fallback place (in a session `--toast-bottom`, on `#toast`, already sits it above the card), the
picture viewer's padding (its fit's insets) and its ✕'s and bar's offsets, and the signed-out banner (`auth_lost.js`, `env()` itself).
On phones, the standalone app also has a 12px body inset, keeping its content below iOS 26's blurred band under the
clock. A new fixed or bottom-anchored piece reads `--safe-*`, never `env()`: the e2e set the names by hand (`web.spec.js`, a portrait phone and a landscape one),
as Chromium has no insets. The theme-color metas are tokens.css's `--bg-top` per theme up to 600px wide (a phone's page starts from that colour at its top edge, so the status bar meets the top bar with no seam), else its `--bg` (`theme.test.js` pins them). An iOS 26 Home Screen app ignores them for the status bar strip: it paints the strip in the body's `background-color`, so a phone's body gradient keeps a `--bg-top` colour layer under it (black strip without one).
In a session, the dock (composer card) shares the history's centered column, at most 960px wide; its right edge follows a classic scrollbar (`--history-sb` on `#dock`, 0 with overlay scrollbars; index.html and `dock_reserve.js`), and the history's bottom padding follows the card (`--dock-h` on `#history`).

## Picture viewer

`picture_viewer.js` (`createPictureViewer`, made once by app.js as `pictures`; `viewer` there is the capabilities
object) shows a picture over the whole page in `#lightbox`, an opaque surface in `--bg` (a diagram's ink is the
theme's text colour, which a dark backdrop would hide on the light theme). A click on an attached image's thumbnail
opens it (its natural size from the loaded thumbnail, else after a `decode()`, showing nothing till then), and so
does a click on a drawn diagram or its keyboard button (`block_host.js`'s `openPicture`: its `data:` URL and its size
from the viewBox; [block-renderers.md](block-renderers.md)). It opens
fitted (`pan_zoom.js fitScale`: inside 24px of padding, the safe areas and the bar, never above 3 ×) and nothing is
kept: every open starts fitted.

- **Zoom is the layout size**: the picture's box (`.pv-pic`, the `<img>` in it at 100%) gets its width and height in
  px, and a 2D `translate` places it. An SVG `<img>` is drawn again at its layout size; a scaled one can be a blurred
  bitmap. No `will-change`, no 3D transform, no animation: a composited layer at the largest size is hundreds of MB.
  The closest is 8 × natural, less when a side would pass 16,000 px or the area 4096² px (`MAX_SHOWN_PIXELS`, iOS
  Safari's canvas cap, as the iPhone's budget); the farthest half of min(fit, 1). A picture smaller than the screen
  on an axis is centred on it, a larger one keeps 60 px of itself on screen.
- **Gestures**, on the surface (`touch-action: none`, so the page under it never scrolls or zooms): one pointer
  drags, two pinch (pointer capture; a cancel is an up); a pointerdown on ✕ or the bar starts nothing. Plain wheel
  moves, Ctrl/Cmd + wheel zooms at the cursor (a Chromium trackpad pinch is a ctrl + wheel), by `exp(-deltaY ×
  0.01)`, not fixed steps. Safari's `gesturestart`/`change`/`end` are always prevented (they would zoom the page) and
  applied only while no touch pointer is down: that is a Mac trackpad; iOS fires them beside the pointers for a
  finger pinch, and applying both would double it. A double tap or click (two ups within 300 ms, neither a move: past 4 px for a mouse, 10 for a finger,
  as |dx| + |dy|)
  goes to max(2.5 × fit, natural) at that point, or back to fit when closer than fit. The `<img>` is never
  dragged natively (`draggable=false`, `dragstart` prevented, `-webkit-user-drag:none`, `pointer-events:none`) and
  has no iOS long-press sheet (`-webkit-touch-callout:none`).
- **Keys** are on the viewer's element, not the document, and stop there: `+`/`=` and `-` zoom, `0` fits (not with
  Ctrl/Cmd held: the browser's own zoom), arrows move, Esc closes. The page's document listeners (the all-sessions
  Esc, a popover's Esc, the reader's arrows, type-anywhere) never see them. It is a modal dialog ("Picture viewer",
  `popover_modal.js modalDialog`); the surface takes the focus on open.
- **Closing** is ✕ and Esc only (a tap on the surface starts a drag). The focus goes back to the opener (a
  diagram's button) without scrolling (`focusBack(…, {preventScroll})`, before hiding); a thumbnail takes no focus,
  so after one it is the page's. A window `resize` (an orientation change) refits a fitted view, else re-clamps; it
  is listened to only while open.
- **It closes by itself**, whatever it shows, on a system theme change (the diagram behind is redrawn; the viewer
  holds the old picture; `diagram_wiring.js`), on a switch to another session or the start page (`session_view.js
  forgetSession`, given `pictures`; the same session again keeps it) and when the all-sessions view opens (it hides
  `#center`, the viewer's parent; `views.js applyView`). A bubble rewritten or cloned while it is open leaves it as it
  is: it holds its own copy of the URL. The toast may show over it (both z-index 50, the toast later); it is modal by
  `aria-modal`, `#center`'s other children aren't made `inert`.
- index.html keeps `<div id="lightbox" hidden><img alt=""></div>` for the picture viewer. The
  viewer adopts it and draws ✕ and the bar with lit at the first open. ✕ and the bar are glass cards
  (solid `--bg-panel` under `body.no-glass` and reduced transparency), by `--safe-*`, and the standalone phone
  app's ✕ is 12px lower, below iOS 26's band under the clock.
- **A diagram's regions** (a renderer that reports them: [block-renderers.md](block-renderers.md#regions)): the
  viewer's layer, `picture_regions.js createRegionLayer`, made by `diagram_wiring.js` and given by
  `pictures.useLayer(layer)` (the viewer as before; one with
  `useLayer` but no `bind`, which never shows the card, leaves the layer undrawn and keeps no card's room). The layer
  adds its own `.pv-marks` child to `.pv-pic` (the box marks by percent, the page's own `<svg viewBox="0 0 1 1">`
  with at most two `<polyline>`s, the hovered and the selected arrow's, and a `role="group"` of buttons), and its card
  (`.pv-sel`, `role="region"` "Selected") and visually hidden `aria-live` line join `#lightbox` after the bar.
  **The pointer path is maths** (`region_hit.js`): the surface keeps its pointer capture, so a drag, a pinch and a
  double tap are as before. A tap that isn't a move (4 px for a mouse, 10 for a finger) goes to `layer.tap` before
  the double-tap bookkeeping: the nearest node or note within 3 px, else an arrow's line (7 px at least) or its
  label's box, else the innermost group; nothing → it clears. A finger (18 px) takes a node first only on its box:
  an arrow's line or label within 7 px beats a node only within the finger's margin (two nodes 30 px apart at a
  phone's fit leave the label between them tappable), then the nearest node within 18 px, then an arrow. One region at a time; two with one kind
  and id select together. The mouse with no button down is `layer.hover` at most once per frame (`#lightbox.over`:
  the hand). **The card's room** (`CARD_ROOM` 64 px, 80 on a coarse pointer, beside the bar's 56) is kept in the fit
  of a picture with regions, selected or not, so selecting never moves a fitted picture and no fitted node is under
  the card; zoomed in, a selected node under the card slides up (`revealOffset`), `TAP_MS` after its tap and only if
  no second tap came (a double tap zooms at the point it hit), a keyboard's selection at once. **Keys**: the nodes'
  buttons (`.pv-node`, a full reset of the page's `button` style, `pointer-events: none`; the reset is in each
  button's inline `style` too, so with a stale index.html they are still see-through and take no pointer) are one Tab
  stop (roving `tabindex`, following the selection); the arrows move the focus to the nearest button that way (along +
  2 × across; a group only when nothing else is that way), Enter or Space is the button's click, which selects; Esc
  clears a selection first and closes second; the card's ✕ clears. When the card goes with the focus in it, the focus
  goes to the cleared region's button, else to the viewer (never `<body>`, where the next Esc wouldn't reach the
  viewer). A focused button never scrolls the surface (its `scroll` is reset). The card's actions row is the layer's
  `actions(region)` (empty for now: the card is the name alone).

## A failed block asked for again

Two modules, owner page only ([block-renderers.md](block-renderers.md#a-failed-block-is-asked-for-again) has the
mechanism): `block_fix.js` (`wireBlockFix`, one call in app.js: the owner's page, `viewer.can("block_renderers")`,
with `<body data-block-fix="auto">`, else null; `createBlockFix`) and `block_fix_note.js` (the line's states, DOM
only). A drawer that fails a block because of the model's input marks it (`block_watch.js failBlock(..., {fixable})`,
`pre.dataset.blockFixable`, the reason kept in `pre.dataset.blockReason`, a bubbling `block-failed` event): a refused
`chi-ui` block (`inline_widgets.js`) and a renderer's own `error` (`block_frame.js` `FrameError.renderer`). `block_fix.js`
listens for that event and scans added nodes (a Revise clone arrives failed) in the turn roots, and decides from the DOM
alone: the newest answer's first 2 such blocks are posted (`POST /api/sessions/:id/blocks/fix`, `postFix`); the worker
also enforces the 2-per-answer limit and remains the authority (`fix_limit`, even if the page or a second tab posts).
A block
that is a fix (`data-block-fixed`) or whose fix failed (`data-block-fix-failed`), an older answer, a third block and a
live worker without the `block_fix` feature (`worker_features.js workerPredates`, with `bridgeUp`) get their line
instead. Nothing is kept across a re-render: a block failing again is posted again, and the worker answers it runs (or
how it went); only the redraw is counted: an answer is read again at most once per turn and block for the page's life
(the route's 200 `fixed` or the event's), and a block failing after it says a fix didn't help. The stream's `block_fix` handler
(`stream_handlers.js`, dep `blockFix`) hands the worker's word over: `fixed` re-reads that turn's answer (`getSession(id,
{tail, turnId})`) and writes the bubble as `answer_write.js`'s `writeAnswer` writes it, which can't find it by its old text; `failed`
and `dropped` say a fix didn't help. Both 202 answers carry the block's key (`data-block-fix-key`); a keyed event settles
only that asked block, leaving another block's give-up timer running. A block is marked asked before its POST, since the
word can come before the 202 (a quick side answer); an event before the 202 or an older worker's keyless 202 keeps the
all-asked fallback for unkeyed blocks. A 202 after the word starts no give-up. No word within 60 s of a 202: the line
gives up (today's words and Ask in chat);
a session switch drops the timers. The line's words are `data-text` (CSS), Ask in chat a button whose label is CSS
(`data-label`) with an `aria-label`, one delegated click listener per root; it fills the composer after the draft
(`widget_picks.js withDraft`), never sends. "Drawn after a fix" (`.block-note.fixed`) follows a `data-block-fixed`
block once its figure is placed; a click on it copies nothing (a failed block's line copies its error). A reload's drawn turn takes the saved answer when `block_fixed` is on its item (what
streamed is the block before the fix: `turn_block.js savedAnswer`).

## The stage's modules

`stage_view.js` wires the stage: its `refresh`, the lifecycle (`turnStarted` … the hand-off) and the event API app.js
calls. **A new stage feature goes into its own `stage_<feature>.js`, wired in a few lines; each module resets itself
from `emptySlots`.** `npm run lint` holds it (`samagotchi/stage-size`: every `stage_*.js` at 500 lines;
`samagotchi/stage-view-size`: `stage_view.js` ratcheted down with each move, never raised). Beside the older ones
(`stage_model.js`, `stage_slots.js`, `stage_frame.js`, `stage_watch.js`, `stage_asking.js`, `stage_waiting.js`,
`stage_opened.js`, `stage_owner_wait.js`, `stage_cards.js`), the modules split out of `stage_view.js`:
- `stage_dom.js`: the nodes (the status row, the pager, the slots, the chip, the queued slot), plain, no behaviour.
- `stage_quiet_clock.js`: the quiet signal's clocks (the last event, the stream down, the grace after the page shows
  again; `tick`, `alive`), drawn by `stage_stall.js`, whose factory keeps its signature (the mixed-cache rule).
- `stage_answer.js`: the answer read from its top at the end (`showAnswerTop`), an answered card's line kept in sight
  (`settleAnsweredCard`), the prompt's first words (`promptWords`).
- `stage_pager.js`: one docked card at a time, the others behind it, the status row's "‹ 1 of 2 ›" (`drawDocked`, the
  focus moved to the card in front, the pager's buttons).
- `stage_cloud.js`: the cloud, the turn block's steps above the chip (`setCloud`, `openStep`, the headline's peek, the
  chip's and a ref's `ref:reveal` opening it).
- `stage_handoff.js`: the hand-off and its fold (`handOff`, `finishFold`, `wholeTurn`, `cancelFold`, `FOLD_MS`, which
  `stage_view.js` re-exports for `dock_reserve.js`) and `OPENING`, what opens a turn in the history (`reload_check.js`
  reads it). Its state, the turn sliding away, outlives `emptySlots` on purpose: the fold runs after the turn's release
  and ends by clearing the stage; the view's `reset` drops it.
- `stage_place.js`: where a row or a card goes while the stage holds a turn (`place`: the hand-off settled first, the
  late recap above an opened turn, the queued slot, an opened turn's row, the docking, the lead-in, the slot order, the
  step limit's hand-off); `stage_view.js`'s event API delegates to it. At a turn's start `takeQueuedRows` moves the
  plain messages still queued in the history (sent behind a `!`, say) into the stage's extras, below the turn's card, as
  a reload places them; the lines queued for after the turn go to the queued slot (`QUEUED_CHILDREN`). A message that
  waits while no worker runs the session (delivery `next_start`) is such a plain one: `bubbles.js` drops that delivery
  from all of them at the first `turn_started`, and puts an end line above them.
- `stage_probe.js`: the perf probe (`?stage_probe=1`, kept for the tab, or `<body data-stage-probe="1">`: `measured`,
  `chiStageProbe.report()`), around
  `refresh`; `script/stage-perf-probe` drives it ([testing.md](../testing.md)).
- `stage_missing.js`: the "the session runs, the stage shows nothing of it" check — the bare status row
  (`runningWithoutTurn`), the `data-stage-missing` mark and one console line per session visit. Its rules
  (`missingReason`, `stageCovered`, `readCounts`) are pure; the numbers come from `getBoundingClientRect`.

## A running session without a turn

A session whose status is running should always have its stage: the turn in progress, or, when the page has nothing
to draw, the bare status row ("running" plus Stop turn). `stage_missing.js` checks at the end of a render
(`session_view.js renderSessionView`), at the hand-off (`onHandedOff`) and at the end of a fold
(`stage_view.js clearStage`), then again on a resize, a composer that changed size or a status change. When the
session runs and `turnDom.holds()` is false, it calls `runningWithoutTurn(true)` (a no-op while a turn is held or
folding); a status that leaves running — through `turnEndStatus` or the hub, not only `setTurnRunning` — clears the
row. It also marks the stage `data-stage-missing`: `"1"` when it holds no turn, `"covered"` when it holds one but
its status row's rect is off the window or below the composer card's top edge (the user's own tall or folded
composer: reported, not fixed), and warns once per visit with counts only — `live_read`, whether `current_turn`
came, the replay's event types with their counts, the last replayed end event's turn id beside the running turn's,
the stage's and the composer's rects and the composer's saved floor and fold. The line waits for the task's own work
(a microtask): a re-read resets the turn view and draws its read in one task (`session_sync.js resync`), so the
reset's check sees the stage before the read filled it, and the render's check clears that mark before any line. The show's `live_read`
(`SessionShow#live_snapshot`: "ok", "none", "failed") says whether the snapshot read that fills the page came from
a live worker; chi web logs the why and the elapsed ms when it did not (bridge.md, The show). The e2e stage check
(`spec/e2e/support/fixtures.js`) reads the mark.

## The stage's height

`stage_frame.js` is the one writer. The cap is a ceiling: 60% of the page, 80% with the cloud open, 85% with a raised
cap, and never above the session panel (less the card, its offset from the panel's bottom as computed: index.html
`--dock-bottom`, and 16px). The frame is grow-only while a turn runs, so a change inside the stage never moves its top
edge, with **a shrink for each asking form and after an answer** (`forgetContent`):
- **the asking form**: each card that docks (it opens, or finds opened, the turn in the history, below): the stage shows
  that card alone (`stage_view.js place`, in the card's task);
- **an answer that leaves another docked card**: it fits the card now in front once the answered card leaves the
  stage. Paging between cards does not change the height. When no card remains, the shrink is at **the next step after
  a blocking card's answer** (`stage_view.js releaseHeldWait`, from `generationStarted`). The
  `held-wait` class says it is due: set with `waiting`, cleared there, so a later step, which calls it again, does
  nothing. What goes together: the live slots' waiting height, a raised cap, the tallest content seen. With one card,
  at the tap nothing moves: it collapses to its line inside the held frame and the stage's scroll stays, unless the line
  would be above the view (a reader who scrolled down a card taller than the stage), when it comes back to the view's
  top (`settleAnsweredCard`). With two cards, answering the one in front fits the frame to the one left; paging alone
  never changes it.

**The stage's fold** (`stage_model.js stageCollapsed`, `stage_asking.js`): collapsed to its status row the stage holds no
frame (`frameTarget` returns null) and an unfold refits to what shows. Three things decide it, kept apart: the user's
**choice** (the ▾ by hand, in memory, written to the session's `chi_stage_collapsed:<session>`; read again only when
a session's view is drawn, `stage_asking.js reloadChoice` from `session_view.js applyPrefs`, never to decide
meanwhile, so another tab's write doesn't apply live; a session never folded by hand takes the page's default,
`web.stage_collapsed`), **revealed** (a ref's "show in turn" opened it for this turn; the choice stays)
and **the docked card's fold** (the waiting card the user folded, by its key, held in `chi_asking_fold:<session>`
in sessionStorage: this tab's own, so a reload or a resync mid-turn draws it folded as it was — `stage_waiting.js`
writes it on the fold and reads it back in `trackFold` once the replay has drawn the card; it goes when that card is
answered, cancelled or resolved (`stage_waiting.js settle` with `done`, from `question_cards.js onSettled`: only the
fold that names that card, so a replay or a history question answering another card leaves it), when the fold drops,
when the turn hands off (`clearFold`), and when the page opens another session (`session_sync.js select`, only when a
session was open); `reset` clears the memory only, so the replay can take the fold back). In the
asking form only that fold counts: the ▾ and a tap on the folded row set or clear it and write nothing to
`chi_stage_collapsed:<session>` (another blocking card that comes to wait meanwhile
drops it, so the stage opens on the front card), so a card always arrives open (in the card's task, before
`question_cards.js focusWhenIdle` focuses it) and a new one never matches an old fold; the same card drawn again with its
id keeps it. The fold reads the registry, which every answer settles in its own task, so a card answered in the same
task no longer holds a click. When the form ends (an answer, a dismiss, a cancel; `emptySlots` for a reset, a
session switch, the next turn) the stage is as the choice and revealed say. `refresh` applies it (`drawCollapsed`: only
when it changed, no refresh of its own). Folded, the status row's `.ts-mini` says what the shown card asks
(`stage_asking.js foldedText`: a question's `.question-text`, an approval's summary and its command's first line, a
plugin card's `.card-title`; `foldedRowText`, `.ts-mini-question`: first line, the whole as its title, the UI font)
instead of the running call; on a phone the step and the timing leave the row and the text wraps to a second line.

There is no asking slot: the reply that asked is the lead-in bubble in the history, or nothing. One card raises the cap:
a blocking approval too tall for the stage's view, a delegate's relayed one too (`raiseForApproval`, the registry's
`approval` flag, `stage_frame.js fitsCap`). It opens at its question and command (`revealTop`).

## A turn opened in the history

Every card that waits for the user docks (`stage_asking.js docks`: a `PENDING` card but the step limit, or an `ASKS`
card, placed before the turn's end): the stage opens the turn in the history (`stage_asking.js openTurn`,
`stage_opened.js`) and shows the card alone. **The lead-in:** chi's own question or approval
(`.bubble.question[data-kind="question"]:not([data-relay]), .bubble.question[data-kind="approval"]:not([data-relay])`)
whose step wrote text gets that text as a bubble in the history (`stage_asking.js leadInText`, the reply from
`askingGen`: live, the step whose call runs; in a replay, below); a relayed card, a hook's question and a card without
a lead-in message get none, and then a reader who was at the history's end follows the turn's move (`atEnd`, read
before it). **The step limit** never docks: its card arrives after the turn's end and hands the turn off at once
(`place` calls `handOff`, not the in-use watch; the end read doesn't hold it either), so the card sits right under its
turn in the history, as a reload draws it; a piece removed while the turn slides (the old continue card the step-limit
question replaces) stays gone.

| Piece | Where, from the opening to the turn's end |
|---|---|
| The prompt, the steps block (closed; its steps in order from now on, `turn_block.js inOrder`) and the rows the extras held | the history's end, in `handOffOrder`'s order (`history_end.js moveToHistoryEnd`). A lone step's block keeps its chrome there (`data-opened-turn`, until the hand-off), so its summary leads to the step's text when no lead-in shows it (a hook's question asked before its call's row) |
| The reply that asked: `.bubble.said` (`data-question-id`, `data-said-turn`, never `data-turn-id`: that marks an opening) | the history's end, in the card's task; raw, then its markdown; `.pending` ("asking you", the amber edge) while its card waits |
| Rows that arrive (`placeFor` `"opened"`: notes, steered prompts, commands, a card that stopped waiting) | the history's end, in arrival order |
| A card that waits (`stage_cards.js waitsInStage`: `PENDING`, `ASKS`, a warning) | the stage; a docked one shows the asking form (`.asking-form`: the status row and the card; the prompt, the live slots with the working set and the chip hidden), one with a lead-in a "↑ its reason" link in its summary. Two docked at once (check-in still open, then a question or approval): one at a time (`stage_waiting.js shown`; the others `.ts-behind`), the front one first, `‹ 1 of 2 ›` in the status row (`.ts-pager`). A warning stays beside the card. A `PENDING` card in the stage has no toggle of its own (a capture listener refuses the summary's click, tested at the click, so `question_cards.js` sets no `data-toggled`; the summary is out of the tab order, without its ▾): the stage's fold is the one (The stage's height) |
| A docked card answered or cancelled | right under its lead-in (`settle`), also after the turn's end; one without a lead-in at the history's end while the turn runs (after the turn's end it stays in the stage for the hand-off). Its own clamp is hidden while the lead-in is there (CSS). A card that stopped waiting goes there before a row placed after it in the same task (a replay) |
| check-in docked, nothing blocking (`.asks-live`) | the status row says the running call (`liveSlots().tool`, `foldedRowText` with `running`) after "waiting for you", then the turn's time; the dot keeps blinking; the live step's text streams under the card (`.ts-asks-text`), the row's word "writing" meanwhile (`stage_model.js phaseLabel`; `data-phase` stays "waiting for you"); at the turn's end `placeAnswer` empties it in the task that fills `.ts-answer`. The composer's delivery line reads blocking cards only (`stage_view.js phase`) |
| Live slots, the streaming answer, the end line, the queued slot | the stage, as before (no steps chip once opened: the steps line in the history says the count; a tick or a ref still reveals a step there); the hand-off appends what it still holds |

A turn released without its end (a lost `turn_completed`, the next turn's start) drops its reasons (`stage_opened.js
drop`) and leaves the rest; a late recap goes above an opened turn (`place`). The reload check's turn starts at its
opening: its prompt, else a wake's note (`data-opening-id`) right before it, notes that reached the history mid-turn
included (`wholeTurn`).

**Where the waiting-card state lives:** `stage_waiting.js`, one registry per stage keyed by a card's id (`q:<qid>`,
`c:<card id>`, `continue` for the old continue card), never by its node (`card.js drawCard` may swap a plugin card's
DIV for a DETAILS; a resync draws a question card anew). **Fed from data:** `place` (`stage_place.js`) adds
(`arrive`: the kind, docked, approval and the folded row's `summary`), taking them from what the card's maker said
right before placing it: `question_cards.js onArrive` (app.js passes it to `turnDom.expectWaiting`) and
`cards_place.js upsertCard`'s `expectWaiting`, both from `card_kinds.js` (`questionWait`, `continueWait`, `cardWait`:
the same rules and text functions the cards are drawn by). The card's node is read too (`waitingKind`,
`isApprovalCard`, `stage_asking.js foldedText`'s DOM read): a cross-check that warns once per key ("stage: waiting
kind differs", "… summary differs"), and the fallback for a card placed without its data. **Settle is the one way out:**
`question_cards.js` settles through its
`onSettled` hook (answered, cancelled, replaced, removed, the continue card resolved or dropped; `{done: true}` for an
answer, a cancel or a resolve, which also removes that card's kept fold), `cards_place.js upsertCard` settles a plugin
card redrawn without its actions (`only: "asks"`) or neither asking nor a warning (`only: "warn"`); one redrawn in
place that still waits (check-in's new title) patches its entry after those settles (`turnDom.updateWaiting`: kind
and summary, its order and docking kept; if its entry is absent, it arrives in place), `turnEnded` the warn cards
that leave, `session_view.js endTurnView`'s cancel of a question still pending goes through `onSettled`, and
`emptySlots` resets it (a resync's and `workerGone`'s reset too). Nothing on the page reads the slots back against
it: the tests do (`stage_cuts_parity.test.js`, after every event and at each cut: no entry without its waiting card in
the extras or the tail, no waiting card there without its entry; the e2e's stage check at each test's end, reading the
registry off the stage's node, `#turnStage.chiWaiting()`).
The registry's order is the stage's: blocking cards before the asking ones, arrival order within each, and `place`
puts a blocking card before check-in's in the slot, so a live page and a reload agree whatever the replay's order. The
asking form's card is the shown docked entry, the fold is the folded key (`stageCollapsed` compares keys); `opener`'s
lead-in Map is keyed the same way (a card drawn again with its key keeps its bubble: `relink`). `pendingCard`,
`asksCard`, the approval's cap, the summaries' tab order and the frame's waiting card read the registry.

The stage says where the block is (`blockPlace`: cloud, answer, history; `data-block="history"` on the stage for
`refs.js turnBlockOf`); the chip and a tick reveal the block or a step in the history. **Follow:** every row that reaches
the history follows a reader who was at its end (`atHistoryEnd`, read before the change); a reason is read from its first
line instead, and the history is marked `data-reading` until that scroll ends so the bottom reserve's own follow
(`dock_reserve.js`) doesn't take the end back. A reader scrolled up is never moved. **The end fold** (`finishFold`, after
the pieces, in their task): the reasons go and each answered card's two-line clamp says it, as the turn reloads; the first
row in view after a reason keeps its place when the history has room to scroll. The hand-off also waits while the pointer
or a selection is in a reason (`stage_watch.js alsoWatched`). The reload check gets the turn from its opening (`wholeTurn`).
**A reload or a resync** draws the same picture: `renderSessionView` replays the running turn (`data.replay`), in which
the asking call may have completed when its `question_requested` comes (`TurnAccumulator.join_events`: a question's
always, an approval's once it is answered), so the asking step is the last one whose last call is the one that asks
(any of its calls: `ask_user_question`; for an approval the tool it approves, the card's `data-tool`) and whose reply no
question card of this page took yet (`stage_asking.js askingGen`, `asked`; live, the step whose call runs). Live or
replayed, a step's reply is one card's lead-in: a second approval, or a question after an approval, of the same step has
none. The replayed card opens the turn as live; a question answered earlier in the turn settles under its reason with the
replayed `question_answered`, and `releaseHeldWait` reads a pending card, not the `waiting` class the replay's one task
hasn't refreshed yet.

**After the turn's end, reloaded:** a drawn turn's pieces beside its block come back in the order the rows above left
them, live (`turn_settle.js settleOrder` over the drawing's events): a reminder or a merged line where it arrived; a
question with a lead-in at its request (the turn opens first: what the extras held goes to the history before the
lead-in, as `openTurn` does), one without at its answer; a card that waited when it arrived (its arrival
wait is the drawing's first `part_settled` for it, `Bridge::TurnAccumulator#fold_card`: the card part keeps only its
latest version) where it stopped waiting while the turn was opened, else at the hand-off; what still waits at the end
goes last (a warning with the block's kept cards). A question is drawn as an empty slot (`turn_block.js questionSlot`,
`data-question-slot`, stamped `data-drawn`) that `cards_place.js placeResolvedQuestion` fills with the resolved card
(its lead-in as before); a turn drawn without its question events (an older drawing) gets today's place (before the
lines steered after it and the answer), and `placeSnapshotCards` drops a slot no question came for. `history_shape.js`
reads an empty slot as a `question` item, which the reload check drops with the cards. A drawing written before
`settle` parts orders its cards by their latest version. **Mid-turn**, a reload or a join still can't say when a card
stopped waiting (the replay has no cards; the snapshot's are upserted after it): `stage_cuts_parity.test.js` lists
those differences. The approval question is asked after its call's `tool_call_started` (`ToolRunner#run`:
`settle_ask` runs after the row); a `before_tool_call` hook's question is asked before it (in the gate's `evaluate`),
where live shows no lead-in but the reload gives it one (not fixed).

## Frames

During a turn the cost is frames, not code: JS, layout and style are each a few percent of a core, while an animation
that updates at 60 fps keeps the compositor and GPU busy (25-50% of a core with nothing to show). Moving a pulse to
`transform`/`opacity` on the compositor still costs most of that, because the composites go on; the update rate is what
counts. So:

- **An infinite animation is stepped, moves only `opacity` or `transform`, and stops when the turn waits.**
  `spec/web/public/frames.test.js` reads every page and stylesheet for the first two (`.card.skeleton` is the allowed
  exception: loading only), and for its off switch under `prefers-reduced-motion`.
- The dot, a running tick and a live step's dot share `live-blink 2.4s steps(16)`. `steps()` applies per segment and the
  keyframes have two, so that is 13 updates/s: a third keyframe would change the rate. The spinners are
  `init-spin .8s steps(16)`, 20 updates/s.
- A blocking card (`.turn-stage.waiting`: a question, an approval, a delegate's relayed one, whose parent's turn blocks on
  it) stops them all, so movement means chi is working; `stage.spec.js`'s question scenario checks it, also after a
  reload. An asking card (check-in) has no `.waiting`, as its turn goes on: docked, its dot keeps blinking and the status
  row says the running call (A turn opened in the history). `.init-spin` is outside the stage (plugin setup only).
- A one-shot fade on something that arrives many times a second is a recurring cost too. A live answer's new line
  appears at once: its fade alone was about a quarter of the streaming answer's total on the Studio (24-25% of a core to
  17-19%). The headline's `ts-fade` stays: turning it off saved nothing measurable.

A running turn's text reaches the page at most every 100 ms (`turn_block.js FLUSH_MS`): a chunk only marks its step dirty,
and `flush` writes the dirty steps, follows and runs `onChange`, which refreshes the stage on the next frame
(`stage_view.js scheduleRefresh`, unthrottled: a collapse or a card stays immediate). The first chunk after a quiet
interval flushes on the next frame, so a first token isn't late; one inside the interval sets a timer for the rest, which
then asks for a frame, so a hidden tab's flush still pauses. A chunk that opens a step applies at once. What must not wait
writes for itself: `generationCompleted` and a step's close write its text, a card's refresh reads the model.
`reset`, `turnEnded` and `flush` itself cancel the timer. A frame already requested can't be cancelled that way, so it may
run `flush` with nothing to write, which doesn't count as a flush for the interval.

**Quiet (stall).** The dot blinks the same whether the model works or the line went dead: the Bridge's idle `: ping`
never reaches EventSource's JS, and a running tool sends nothing between its start and end. So a running turn that
has had no event for a while says so (`stage_stall.js`; the code says "stall" — `stallOf`, `.ts-stall`,
`data-stall` — the user reads "quiet": `liveSlots().quiet` and `stage_model.js QUIET_MS` are other things). Alive is
any `stage_view.js` call a turn event drives (`turnStarted`, the generation and tool events, a chunk, a notice, a
steer, a card, a place, `questionRefs`; a replay's count too). Kind A (streamed, or between steps) reads "quiet 0:40 ·
no new events" from 30 s, louder from 90 s; kind B (no token yet in the step; a joiner counts from the snapshot's
generation age, `delivery_line.js genAge`) reads "thinking quietly 0:50 · no tokens yet" from 45 s, louder from 3 min.
A phone shows the short text. Nothing is said while a tool runs (its own clock, `.ts-tool-clock`, from 10 s instead),
a blocking card waits, the live timing line has a note (a retry, plugins' setup: `live_timing.js note`), the turn has
ended, or for 5 s after the page shows again (`visibilitychange`). The open session's stream not live for a second
(`session_sync.js`'s stream handle gone, or not opened yet: `workerGone` until the resync streams again, a dropped stream's retry until it opens; `streamLive()` reads the handle's `opened`) reads "reconnecting… · events paused" and wins.
It ticks on the live timing line's clock (app.js `createLiveTurn`'s `onTick` → `turnDom.tick`; 200 ms, then 1 s) and
writes only when its text changes. Expanded, it is a right-aligned span in the now row, its tint by level
(`.ts-now[data-stall]`); where the now row doesn't show (a collapsed stage, a plain turn's), its short text follows
the timing line in the status row (`.ts-stall-head`). Hooks: `.turn-stage.stalled` and `data-stall` (1, 2, net) on
the stage's root. The dot keeps blinking meanwhile.

## The working set's reader

What chi has of one working-set item ([working-set.md](working-set.md#timeline-what-the-model-has-of-one-item)):
`ws_timeline.js` is the pure part (the server's events into cards newest first, reads merged by state, and between the same edits, into line
slices, the file strip, the peek's pick, the step tags from the item's `runs`: working_set.js `itemsOfTurn` keeps each
row's `tool_id` with its place), `ws_cards.js` the cards' templates (`diff_view.js` for diffs, `.read-line` for lines),
`ws_peek.js` the popover's peek (one row at a time; working_set_view.js draws it under the row; the popover is 520 wide
open or closed, so no row moves sideways, and a peek grows a phone's sheet to `SHEET_TALL`: `chip_popover.js` reads
`width`/`sheetShare` as functions per placing), `ws_part_peek.js` the "From the start" rows' prompt peek (the part
route's text as sent, the tools' names and sizes, a tab per hold with the item peek as a read's tab; one peek open at a
time across both; [working-set.md](working-set.md#prompt-parts-as-sent)), `ws_reader.js` the reader and the wiring
(`createWorkingSetPreview`: the peek, with the prompt peek as its `part` (no new export: a view without it, an older
cached one, draws today's rows), the reader, `attach(workingSet)`
for the set, its jumps and its list, and `whatChiHas` for refs.js), `ws_way_in.js` a tool row's `timeline` button (a
flag turn_html.js reads; on only once the reader is attached). State: the reader's own closure (the open item, its
answer, the tab), never `store.current`. The reader is a `section` in `#center` over the history and the composer
(both `inert` while it is open, so their scroll place stays; a phone's is `position: fixed`). Each item answer goes
through `createLatest` keyed by the session and the item, and an answer older than the drawn one within one running
turn (same `turn_id`, lower `at`) is dropped (`ws_item_sig.js olderAnswer`); a new server snapshot (`onServer`, and the
peek's `refresh` on an event) asks again only when the open item's server signature changed (`ws_item_sig.js serverSig`:
its `count`, `ops`, `tokens`, `state`, `has_drop`, `pinned`; mid-turn the route answers the running turn's view as of
its last step). The peek asks `latest=1` (only the events `peekOf` picks, and `counts`), the reader the whole
timeline. Leaving the session closes it and the peek: `session_view.js
forgetSession` (a switch, the start page, + New, a deleted or archived session) calls `wsPreview.reset()`, so
`#center` is never left inert, whatever the next session's GET does; close gives focus back to where it was at the
open (not after a jump or a reset). Styles: `ws_preview.css`.

Markdown in both (`ws_markdown.js`): a memory's text (a read, a write, its overlay, the greyed "what it was") and a
whole read of an `.md`/`.markdown` file (a slice from line 1 with a `lines.whole` read; in the peek, a whole read
that isn't a preview) render; a slice stays numbered source (it can start inside a fence, and its line numbers are
the strip's jumps), an edit or a write its diff, a fetch its text. A leading front matter is taken off and shown as
source above the HTML (a read of several memories is one text, so only the first body's is). The HTML is
`markdown_place.js renderMarkdown`'s (app.js passes it to `createWorkingSetPreview`), put in with lit's
`unsafeHTML` (sanitised on the server); the reader makes the one cache (`createRenderCache`: about 50 texts, HTML
only, a null not kept so the next draw asks again, one request per text at a time, a text whose JSON body is over
the route's 64 KiB answered null without a request) and hands it to the peek (`createPeek`'s `md`). HTML that comes
redraws the reader while an item is open and the peek while one is (`peekChanged`). Until it comes, and without it,
a card draws its source and has no switch. The reader's cards carry a `rendered | source` switch (`data-wsr="view"`,
one choice per open item in the reader's closure, back to rendered when another item opens, not stored); the peek
has none. A slice card carries its first line (`data-first`), which the strip's band jump falls back to on a
rendered slice (no `.read-line` in it).

## The peer exchange

A send to a paired peer (claude-peer's `claude_send`, codex-peer's) and the peer's answer, linked in the owner's
conversation ([bundles.md](../bundles.md#the-claude-peer-bundle), In the web; the store: [peers.md](peers.md)). The
data is the server's: `GET /api/sessions/:id/peers` (owner only, read from the session's files without a worker: the
mailbox, the receipts and `PeerExchanges.joined` over `peer_exchanges.jsonl`) gives each peer with a mailbox folder,
its pairing (`paired_at`, `address`, `can_send`), its newest messages with their receipts and the receipt's words
(`words`: "held · peer turns"), and its last exchanges, newest first, with their `state` (waiting, answered,
none_expected, failed) and an answer's `serial` and `verdict`; a send row carries the send's id as its `peer` ref, a
peer's message note its `peer` hash (`peer`, `label`, `re`, `summary`, `serial`, `verdict`, `agreed`, `box` for a
mailbox message, and `inline` when the note's content holds the peer's text). The page joins nothing; the one parse is
`peer_text.js`'s cut of an `inline` note's text block.

- `peer_data.js` (state): `listPeers` (an older chi web's 404 is an empty list) and `createPeers`, the page's one model
  of the open session's peers (app.js `peers`, made only with the `context` capability, so a participant's page has
  none): its own closure holds the last read for the open session (`createLatest`: an older read, or one for a
  session left, is dropped); `exchange(id)` (the newest of an id: each send has its own, but an older chi's resend shared one), `answer(name, serial, re)`, `peers()`. It
  is the peer chip's only feed, so the page reads it for every session it opens (`hasPeer: () => true`).
  Read again on: the session drawn (`session_view.js renderSessionView`, through `peerLinks.drawn()`), a
  `context_added` with `peer`, a `chips_updated` with `peers` (a receipt changed: a batch's, after its notes' `context_added`, a
  turn's start or end, a worker's start; [peers.md](peers.md), The receipts' calls; an older worker sends none), a `tool_call_completed` with a peer ref, `command_ran` (a `/claude validate`), window
  focus, a peer bundle's `card` (`/claude pair`'s list) or `hook_notice` (a wait that ran out), which the worker marks
  `peers: true` (`EventRoutes#route`, from `PeerRegistry`: the bundle declared a peer, whatever its name; a worker of chi
  0.224 or older marks none: its card and line are drawn, and the chip follows at the next read), and a 60 s tick while an exchange waits or the session waits for a peer
  (`waiting` on its row: the chip turns paired, or goes, on a phone with no focus event); a `turn_completed` redraws without a fetch (`touch()`) (one interval, cleared with the session: `forgetSession` →
  `peerLinks.reset()`). The peer chips read the same model: its `onChange` also calls `contextChips.peersChanged()`, and
  the chips' own load (a session opened) calls `peers.refresh({ reuse: true })`. A pairing made from the peer's side
  sends the page nothing: the chip appears at the next read (a focus, a peer note, a send).
- `peer_wait.js` (pure): `waitingChipModel` ("Claude · waiting 8 min", state `awaiting`, apart from a send's
  `waiting`; the app it names is the row's `app`, the wait mark's, else the label), `waitingPopoverTemplate` (the wait, the minutes left, Cancel: `context_chips.js cancelWait`, the
  Unpair route with no confirm), `waitMinutesLeft`. `peer_chip.js peerGroups` admits a row with `paired_at` or
  `waiting`; a waited-for one is drawn by these.
- `peer_mailbox_api.js` (state): `getPeerMessage(id, name, serial)` (a message's text: View latest answer, a
  mailbox note's "Read the full answer") and `unpairPeer(id, name)` (`DELETE …/peers/NAME`).
- `peer_exchange.js` (pure): `peerRef(row)`, `stateText` (long and the phone's short words, both drawn; CSS picks),
  `pillTemplate` (a button with ↓ once answered, a span otherwise; its title the row's output text).
- `peer_note.js`: `peerNoteTemplate`, which `turn_html.js noteBubbleTemplate` draws a note with `peer` as. It keeps
  what an opening note has (`bubble note`, `turn-start`, `data-opening-id`, the time title), so `TURN_PROMPT`,
  `card_stamps.js`, `stage_handoff.js OPENING`, `reload_check.js` and `revise_stack.js` (its `.note-text` is the
  summary) read it as any wake note. A live `context_added` wake note carries `turn_start`/`turn_id`, so live and reload
  agree on its opening. With `peer.inline` the peer's text goes in `.peer-text` under the summary (an
  element of its own, not a `data-peer-slot`, its source in `data-peer-md`): already as markdown when a history
  read sent the note's `peer_html` (`MessageDisplay#peer_text_html`, `PeerNote.text_of`, rendered and
  sanitized as an answer is), else as plain text (a live `context_added`, an older server), the "what chi told the
  agent" fold shows the content without the block, and the bubble carries `data-peer-inline`. Without it (an older
  session, a message over the cap) the bubble draws as before. A mailbox message's note (its hash has `box`) carries
  `data-peer-box` and no source; an older context answer's keeps its `<peer>-outbox` source as `data-peer-source`.
- **The answer's row** (`agent_runs.js`, drawn by `agent_rows.js`; its key `answer_fold.js answerKey`): every peer answer
  in `#history`, short too, starts closed as one row before its bubble, `<name> <verdict> <summary> N lines` in a plain
  panel box with no chevron (`.answer-fold.peer`; the verdict in the text colour whatever it says). `peer_row.js`
  (pure) gives the words: the verdict as `verdictWord`'s lower-case word, none without one; the summary the peer sent
  without the verdict mark it wrote into it: the server's (`PeerNote.said`, the payload's `said`, on the bubble as
  `data-peer-said`), else, for a note saved before `said` or an older worker's, `summaryWithoutVerdict` (its port's
  twin: the last `VERDICT X` when X is the server's verdict, the punctuation it leaves tidied; both run
  `spec/fixtures/peer_said_cases.json`; it goes two releases on), else (`.note-text` marked `data-fallback` by `peer_note.js`) the first
  line of the peer's text; N the lines of the peer's own text (`.peer-text`'s `data-peer-md`), never the bubble's copy
  text, and no length without a body. A tap opens the bubble under the same line (the box's top edge; the bubble's
  `.under-row` class drops its own head, verdict and summary, which the row says, keeping the ↑ to the send), a
  second closes it; opened by hand is kept with the reports' in the fold store's `open` list, keyed
  `peer:<name>#<serial>`, else `peer@<opening id>`; with neither, no row and the bubble stays open. A jump into it (the
  send pill's ↓, a claim link) opens it through `history_reveal.js`, not saved. An answer that arrives while a turn
  runs sits in the stage, open (`stage_place.js`), and gets its row at the hand-off; the arrival motion
  (`ts-arrive`) plays on the row, never on the hidden bubble. `revise_stack.js historyTurns` takes the row as its
  note's head, and `cards_place.js afterTurnEnd` walks over it as over the notes. Next to a report, another answer or a
  note it joins their run line (The notes rows and the run line).
- `peer_text.js` (pure): `peerBlock(content)` cuts the text out between the first `[PEER MESSAGE from …]` line and the
  last `[END PEER MESSAGE]` line and undoes the `PeerNote.block` mark on forged frame lines
  (`PEER_FORGED_OPENINGS` and `PEER_FORGED_LINES`, the Ruby `PeerNote::FORGED_OPENINGS` and `FORGED_LINES`, and the same line breaks and leads
  as `Steer::FORGED_BREAKS` / `FORGED_LEAD`: `peer_text.test.js` keeps the lists alike and undoes the Ruby specs' cases);
  null without a block.
- **The slot idiom.** Finished rows are never drawn again and a reload makes them anew, so what arrives later is
  drawn into empty slots the templates leave: a send row's `<span class="peer-slot" data-peer-ref>` after its params
  (`turn_html.js toolRowInnerTemplate`; the row's output line isn't drawn on a send that didn't fail, its text the
  slot's title), an answer's ↑ (`.peer-up-slot`) and "Read the full answer" (`.peer-full-slot`), each marked
  `data-peer-slot`, which `history_shape.js` leaves out (an offscreen reload has no model). `peer_links.js` is the
  controller: on the model's `onChange` and after each session draw it renders, with lit, the pill into every slot in
  the history and the stage (two rows of one id, an older chi's resend, show the same newest exchange; an id the read doesn't have reads "not
  sent" when its row failed, or once its turn has ended when its peer's list is under the server's cap of 20
  (`EXCHANGES_CAP`) or holds a send drawn before it; else it is unknown and gets no pill, as are the sends of a peer
  the read doesn't name), the ↑ into each answer (none for an answer no send claims) and "Read the full
  answer" into each mailbox message, and into the last of an older pairing's answers of each source, unless that
  bubble is `data-peer-inline` (its text is there). It
  also swaps a plain inline bubble's `.peer-text` (not `.markdown`: one that came with `peer_html` asks nothing) for
  its markdown (`renderMarkdown`, POST /api/render, sanitized there; an
  optional factory dep, so a cached older app.js leaves the text plain), once per element; `history_shape.js` reads a
  `[data-peer-md]` element as its source, so live and an offscreen reload compare alike. Its one delegated click handler on the turn roots does the jumps,
  buttons, never an `href` (the page routes by its hash): ↓ `revealInHistory` + `scrollIntoView` on the answer; ↑
  `refs.js showRow` on the last row of that id before the answer (its `ref:reveal` opens a folded step or the stage's
  cloud); focus moves to the target (`tabindex="-1"`). "Read the full answer" calls `context_chips.js
  showMessage(name, serial)` for a mailbox message (its peer chip's popover on that message's text) or
  `showText(source)` for an older answer (that source's own chip, or its group's chip on it), in a task of its own (the click's way to the
  document would close it).
- `peer_chip.js` (pure): a paired peer in the session bar. `peerGroups(peers)` gives one group per peer of the
  model that is paired (`paired_at`; an unpaired one keeps its messages but has no chip): `{key: "peer:<name>", name,
  label, peer}`. `peerChipModel` is the chip, the first state that applies: ended (the server's `ended`: a paired peer's inbox socket
  is gone, `PeerMailbox.socket_gone?`, and `can_send` false with it; no kitty call and no bundle state read in chi web), answers only (`can_send` false: a pairing
  with no address), can't send (the newest send `failed` and the pairing not renewed since, `paired_at` past the failed
  send's time ends it, `cantSend`), waiting (the newest validate/question `waiting`, its age the send's), answered
  (its newest message unread: no receipt, `held` or `noted`; with the dot), paired. A peer the read doesn't name, an
  older chi web or a send not in the list is never "can't send": only the server's `failed` is. `peerPopoverTemplate`
  is its popover (scene 2 of the design): where chi sends (the address), how it answers, the last 8 exchanges (sends,
  and messages no send claims as `#N · summary`) with `exchangeState`'s words and the answer's receipt words, View
  latest answer, Status card (`peerStatusCommand`: `/<name>` when the session lists it) and Unpair.
  `context_chips.js` draws it: its chips are keyed (`data-name`: a source's name, a group's `group:<provider>`, a
  peer's `peer:<name>`), peer chips first. The controller asks its **chip kinds** and never branches on peer or source:
  a kind gives its chips (the strip is the kinds' chips joined end to end: peer, source, then plugin), `owns(key)`, its
  `popover(key, {text, now, member})`, `label(key, {member})` (the popover's `aria-label`), `shape` (`{width, sheet,
  className}`: 440, a bottom sheet under `SHEET_MAX` and `peer-pop` for a peer; 380 for a source), `readText(key,
  {serial, box, member})` (what "view text" reads and a failure toast's name), `onLoad` (a session's open: the peers
  read with `reuse`), `ticks` (whether the minute's tick redraws: the source kind while it has rows, the peer kind
  while it has chips, so a waiting peer counts down with no source) and `keyFor` (the key `showText`/`showMessage`
  open), and may give `hasMember(key, name)` and `standsFor(key)` (below); a model that changed calls the
  controller's `changed(kind)` (`peersChanged`). The source kind is in `context_chips.js` (unexported); the peer kind
  is `peer_chip_kind.js` (`createPeerChipKind`, a wrapper over `peer_chip.js` and `peer_wait.js`, with `peerOf(key)`
  for Unpair, Cancel and Status card). **The source kind's groups** (`context_groups.js`, inside the source kind, so a
  group sits at its first source's place among the lone ones; kinds are only joined end to end): two or more unmuted
  rows of one `provider` whose bundle has a label (the row's `group`, its manifest's `context_group:`) are one chip,
  `groupChipModel` ("PRs 3 · 2m": the count in `.ctx-count`, the newest fetch's age, the worst state, the dot when any
  is unread); a lone source, or one with no bundle or label, keeps its chip. The controller holds the open
  **member** (`openMember`, null: the group's list, `groupListTemplate`): a row (`data-act="member"`) shows that
  source's `popoverTemplate` with `back` (`data-act="back"`), focus on back or on the member's row again; view text
  and detach act on the member (`rowAt(key, member)`); `follow` puts a member that left back on the list, and a group
  that fell under two closes as any chip that went. `standsFor` maps a key no longer drawn to the chip that stands for
  it (a lone source that joined a group: the group; a group down to one: that source), so the focus follows it on a
  redraw and on close. A popover click that redraws its own target (`ownClick`, as `chip_popover.js` has it) isn't a
  click outside. The group has no action of its own. The actions stay in the controller; a source is grouped only by
  its bundle's label (a `claude-outbox` source is an ordinary chip); an open popover stays while its
  key is among the drawn chips; View latest answer reads the newest message (`api.message`), Unpair confirms once,
  `DELETE`s the pairing and reads the peers again (the chip goes; a failure names itself in a toast); after a detach
  or Unpair that took the focused chip, focus goes to the strip's first chip, else the composer (`focusAway`); an
  exchange row is a button only when its send's row is drawn (`peerLinks.hasSend`) and jumps there
  (`peerLinks.showSend`) after closing the popover. Under 600 px the peer popover is a bottom sheet (`sheetPlace`);
  ordinary chips' popovers stay at their chip.
- **The plugin chips** (a bundle's own, `ctx.chips`): the third kind, after the peer and source kinds,
  `plugin_chip_kind.js` (`createPluginChipKind`) over the pure `plugin_chip.js` (`pluginChipModel`,
  `pluginPopoverTemplate`, `pluginChipOpens`). Every kind gets the `GET …/context` read through `onRead(data)`
  (the source kind keeps `data.sources`, the plugin kind `data.chips`; an older chi web's answer has none) and
  `reset()` on a session's open or close and a failed read: the controller holds no rows of its own. A chip is keyed
  `chip:<bundle>/<name>`, drawn with core's `ok`/`warn`/`error` class (`.ctx-chip.warn`, kept when open) and the
  dot; with an `at` its label ends ` · 3m` and the kind `ticks`. A chip with no `body_html` and no actions has
  `opens: false`: `chipsTemplate` gives it no `aria-haspopup`, and a tap only closes another popover. Its card is
  the name, the bundle, the server's `body_html` (`unsafeHTML`, as `card.js` does a card's; the first paragraph in the
  text colour, the rest muted) and the actions through `card_actions.js` (`cardActions`, `cardActionUrl`; own class
  names `.ctx-plugin-*`, never `.card-action`). A kind may take its own `data-act`s (`act(name, target, {close})`,
  asked before the controller's): a command button (`plugin-command`) closes the card and calls `api.command(id,
  line)`, app.js's `sendCommand(id, line, {clientId, card: true})` then `followWokenWorker`, as `cards_place.js
  onCardAction` sends a card's (so the reply shows as a bubble, the line isn't echoed as typed, and no cache-confirm
  asks); a failure is a toast. The stream's `chips_updated` calls `contextChips.refresh()` (one with `peers`, a peer's receipts, calls
  `peers.refresh()` instead: The peer exchange): one `GET …/context` per change per open tab, and an open card follows its chip in place. A lost event (a stream `reset`) reads the
  chips again: the reset refreshes them and resyncs the session (`stream_handlers.js`), and a dropped stream's reconnect (`session_sync.js`) does the same.

## The drafts

`drafts.js` (`createDrafts`, app.js `drafts`) owns what the composer holds: one draft (`{text, chips}`) per session
window, keyed `""` for the start page, else the session's id (app.js `shownDraft()` is the one on view). It is the
only writer of `#prompt`'s value and, through the mount it is handed as its `view` (`composer_mount.js`), of the chips.
Every write goes through it by the draft's key: `setText(key, text, {reveal, focus, caretEnd})` (a pick, a quote, a
block fix's or a widget's fill, a failed turn's line back, the send's ack, the opener, a recalled ↑/↓ entry through
the mount's `setText` hook, a `/` pick through `command_list.js`'s `afterPick(text)`), `putBack(key, text)` (into an
empty draft only: unqueue's), `clear(key)` (the text only: the chips stay), `putChips(key, list)`, `move(from, to)`
(into an empty draft as it is, else the text under the other's and the chips after; `from` emptied, its saved copy
gone), `handOver(from, to, opener)` (continue →: below), `drop(key)` (a deleted session's: forgotten, its previews
freed); reads `text(key)`, `chips(key)`, `has(key)`
(text or a chip).

**The box is a view.** `#prompt` and the mount's chip list are the truth for the painted draft; the others are kept in
the module's Map (per tab, their text read from storage the first time a key is seen). `show(key)` swaps them: the
outgoing draft is taken from the box (a copy of the chips: the mount changes its list in place) and saved, the next
one painted (`setChips(list, {revoke: false})`, `fit()`, the ↑/↓ browsing reset); the same key again is a no-op.
`session_view.js forgetSession` calls it with `store.selected ?? ""` before `composer.newVisit()` and `applyPrefs()`
(the grip's draft class and the fit see the new text), so `select` and `clearSelection` (+ new) both swap; app.js
calls it once at boot, before `selectFromHash()`, which always paints (over a value the browser may have restored) and
covers a page opened at `/` (the Home Screen app's start URL), where nothing selects. A chip's preview URL is freed on
its ×, at its send (`chipsAfterSend`) or when its draft is dropped, never on a swap.

**Saved in this browser**: the text, on every write and every input event (`syncFromView`, the box's input listener;
no save on leave, nor on `pagehide`: `store.selected` is already the next id by `forgetSession`, and iOS gives no
reliable leave event), under `chi_composer_draft:<session>` (`session_prefs.js`, the key from `draft_keys.js`) and the
start page's under `chi_start_draft` (one per browser, not per `?dir`). An empty or white-space draft removes its key.
Chips live in memory only. A text that is a private command's (`/callback CODE`: `private_line.js`) removes it too: it stays in the
box, over a switch of sessions, until a reload, and never moves under another text (`move` drops it, with a notice). `save`
knows it by chi's own names and every private name this tab has seen in a session's commands. A bundle's name may come after
the text was saved: `commandsRead()` (a session's read, a `/reload`) then removes the saved copies of the drafts this tab
has read. A draft of a session not opened since stays until that session is opened, or the sweep of the view settings. Not
covered: a bundle's private command typed on the start page before this tab read a session with that bundle. It is saved, and
sent as the new session's preview (the worker blanks that one as it starts), until a session's read brings its name.

**A line on its way** (`unanswered.js`, `resend.js`). Each message, typed command and bundle button's text goes with a
`send_id`, a UUID of the page's: chi web tells by it a line sent again from a new one and runs it once
(internals/bridge.md, `POST …/turn`). Just before its POST, after its images went up, `sending(key, line, {kind, send,
request})` answers the id and writes the whole request down (`chi_unanswered:<id>`); the draft's saved copy leaves the
line out (`composerAfterAck`). `settle(key, line, error)` ends it:

- answered: the entry and the id go;
- failed (a refusal, no network): the entry goes and the line is the draft's again, its id saved beside it
  (`chi_draft_id:<session>`: the id, its text, what was sent, the armed Verify or Revise), so Enter is the same send,
  after a reload too. A draft that became another text gets the line back (`bringBack`): in an empty box alone, with its id
  and what was armed (never over something armed since); else under that text, the caret left where it is, as a new line.
  Held already (the text begins with it, or has it on lines of its own) or moved along with the draft: nothing is added. Where the
  box is another line on its way, it waits for that one's end (its entry stays till then); typed and sent again meanwhile, it is
  that send, with its id. A draft that moves takes the waiting lines along, and the others on their way come back there. An older
  prompt on view (↑) isn't the draft: `ownText(key)` puts the person's own text back first, as before a move or a switch. In a
  focused box the line is inserted as typed (`insertAtEnd`), so undo still works. A private line never goes under other
  text. `settle` returns which it was, and `failed_send.js` has the notices' words by it: under other text, and with no 4xx,
  chi may have the line already. `known: true` that didn't get through settles the same (`{back: true}`), and so does a
  failed image upload (`uploading(key, line)`, before `sending`: no id yet);
- cut by the page's end (no HTTP status, and `page_leaving.js soon()`: Chromium rejects the POST after `pagehide`,
  Safari before it, after `beforeunload`): all stays, for the next load.

The id is dropped by an edit, a move to another draft (`move`, `handOver`, `follow`) and other things sent with the
same text (images, Verify, Revise): the same words with changed images are a new message, so a notice may promise "won't run
twice" only for a line sent again unchanged. Lines are never matched by their words: the same ones typed again are a new line. A command
whose words stay out of sight is never written down, nor its id saved after a refusal, nor any `/` line of a session whose
commands the page hasn't read (`private_line.js privateLine`, by its name: chi's own
from `<body data-private-commands>`, `SessionCommandCatalog.private_names`; a bundle's by `private` in the session's commands).

As a page loads, `resend.js` takes the entries, once the open session is read: one under a minute old is sent again
as it was, with its id and `resend: true` (chi web starts no stopped or archived session for it), into its own session,
without moving the page. An older or a refused one goes back into its session's draft (`drafts.giveBack`: under what is typed there, and then
without its id, so the notice says that chi may have it already; its images and what was armed too), a gone session's into the start page's. Two tabs may send the same entry: the id
makes that harmless, and an entry that is gone gives nothing back. The owner's page and a participant's in one browser leave each other's (`who`).

An answer with `known: true` (`known_send.js`) means chi had the line already: `queued`, `running`, `done` empty the
box and `resync()` draws it where the session has it (a finished command that isn't in the conversation: a bubble
"already ran"); a resend's `waits_in` (it waits in a `stopped` or an `archived` session) is said in a notice; `removed`, `failed`, `unknown` keep the text, say why, and the next Enter is a new send.

Continue → waits for such a line (`drafts.waiting(id)`: in flight in this tab, or an entry under a minute old): a toast, nothing done.

**One send of a line at a time**: `send_turn.js` holds each line it sends (`inFlight`, `{to, line}` per session) until
its answer, so Enter pressed again does nothing. The start page's send holds the page (`starting`) from before the
pick's await until the create answers, then the line in the new session, before the draft moves there and the page
opens it. Another text sent there meanwhile isn't sent: a toast says so, and it stays in the box. A command is handed to
`composer.js` with the text it was typed as, so what is typed while its session is made stays too.

**A line whose session isn't on view** (another one opened while the create, the open or a pick was awaited): the page
opens the new session only from the start page, else it stays where it is. `deliver` then draws no echo and takes
nothing of the session on view (its running turn, Verify, Revise, button, focus); a start page's line goes as a turn
without a route (the server runs one that is a command), and a toast with Open says where it went, or that it failed
and is that session's draft.

**Async writers use the key they started in**: `send_turn.js` (`key` at the send's entry, before the pick's await; on
a create's success `move("", s.id)` before `await select(s.id)`; the ack's text and chips, a command
ack's clear, the reply's clear, an early restore's refill: all to that key, open or not; `openForVisit`, the Verify and
Revise restores stay gated on the key being on view), `composer.js createComposerCommands` (the equality clear by the
session's id), `unqueue.js` (`putBackTo(text, id)`: into the draft of the session it was queued in when that is empty,
"shown" or "stored", the stored case a plain toast naming it). The stream handlers write the open session's
(synchronous). A gone session (`session_actions.js leaveGoneSession`, the one place: a send's `not_found`, a re-read's
404, the hub's `session_gone`) moves its draft to the start page's before the start page opens, unless a delete from
this tab is taking it (the `deleting` set, filled when the sheet's request starts: the open link of a chain deleted
whole too); `afterDelete` hands the deleted ids' drafts to the link that comes back (`result.unarchived[0]`, a continue undone), dropping them only when nothing comes back. If a send's `not_found` belongs to
a session that isn't open, `send_turn.js` moves that sent line to the start-page draft and shows a toast naming the
gone session instead of leaving it in the gone session's swept draft key.

**Continue →** (`session_actions.js continueSelected`): right after the 201 (`addCreatedSession`), before it looks at
which session is open, `handOverDraft(id, next, created)` = `drafts.handOver(A, A', openerText(created))`: a draft
with text or chips moves whole to the new link (A's saved copy gone), an empty one leaves the link the opener. On
another session at the answer: the toast's Open, that session's draft untouched; still on A (or back on it): `await
select(next)`, then `revealDraft()` (the composer opens, the box takes the focus, the caret at the end). There is no
Restore draft or guess of where a draft came from (the old source and opener-fill rule, gone).
`/continue [TASK]` in the composer (`continue_line.js`) is the same road: `routeSessionLine` answers `{continues, send}`
before any command, and `send_turn.js` calls `continueSelected({id, task})`, then sends TASK in the new link as a line
typed there. `handOver` moves a `/continue TASK` draft as TASK alone (a bare one as none), so no tab can continue the
new link with it, and a failed send leaves TASK in the new link's box. Refused, nothing moves.
A 409 `continued` hands the draft to the link that continues it only into an empty draft of its own, no opener.
A continue made elsewhere (a chain schedule, `chi send --new --continues`, another tab; a send
has no `continued` path) hands the draft over the same way, without an opener: app.js `followContinuedDrafts` at the
end of the hub's `snapshot` and `session` handlers and at a leave (`session_view.js forgetSession`, after the swap),
`draft_follow.js continuedDrafts` naming each continued session with a draft and its chain's newest listed link; never
the session on view (its box is not emptied under the user) nor one this tab's Continue → is taking (`continuing`).
It hands over through `drafts.follow`, which first reads the session's text from storage again when this tab hasn't
changed it since it last read it (a background tab holds the text as it was when it saw it; another tab may have typed
on, or moved it already: storage empty, nothing moves). Several tabs may each run it: the first moves the stored text,
the others find nothing stored, or the next link's draft, and stop. Images live only in the tab that added them: a
hand-over into a link that already holds the session's very text (another tab moved it first, also before this tab's
own Continue → lands) moves this tab's images there too and empties the session's draft (`drafts.handOver`).
Chips moved from A go up again to A' at its send (`images.js uploadChips`, by `chip.session`).

**Swept** with the view settings (`COMPOSER_DRAFT` is in `PREF_KEYS`): only an unscoped list, ids missing from it,
never an empty list (the hub answers its first snapshot empty until its first scan: a page reloaded as chi web
restarts). A session the hub holds with no summary yet is left out of a snapshot: its draft can go then (accepted).
Not kept or swapped: the Verify claim and the armed Revise (cleared on a switch, as before), ↑/↓ history (shared; its
place resets on a swap), the delivery line's armed choice (a switch disarms it: `resetTurnView`'s
`setTurnRunning(false)` redraws the composer with no running turn, and the line leaves `running`).

Two tabs on one session: the last writer wins, no cross-tab refresh. A tab reads a key's saved text once and
saves on a switch only what it changed since it last read, painted or saved that key (`base`): a tab that only
switches away never writes back an older copy over another tab's newer text.

The sweep now deletes draft **text**, not only view settings: another chi web on the same origin (the same host and
port with another state dir, a smoke run on 4567) lists other sessions, and its page's first load sweeps this
browser's drafts of the sessions it doesn't know.

## The bundles' buttons on an answer

`message_actions.js createMessageActions`: the buttons a bundle's manifest puts on an answer (`message_actions:`,
[plugins.md](../plugins.md#message-actions); btw's Ask aside is the first).

- **What there is** comes with the session bar's read (`message_actions` of `GET …/context`, `read`): the rows
  `web.hidden_message_actions` leaves. No bundle code runs in the page: a row is data, and lit draws its words as text.
- **Where**: `revise_stack.js` draws the row under an answer and asks `buttons(turnId, answer)` for these, before
  Revise. `answer_turns.js` says which answers can be acted on; a Verify turn's answer has these buttons and no Revise,
  an earlier version shown by the switcher has none. Three buttons or more in a row are `.many`: on a phone they go
  under the text and wrap. A participant's page never wires the module.
- **Off**: `offReason` disables a button with "restart this session to use …" when the worker is live and older than
  `message_actions`, or its own command list (`commandsLive`: the read reached the worker) lacks the command.
- **Armed**: a tap arms it: the chip over the box (`#actionChip`), the hint in the delivery line's place (its cut and
  queue links are hidden: `delivery_line.js note`). One is armed at a time with Revise. It is the session's, saved
  beside its draft (`chi_message_action:<session>`); emptying the box keeps it. When its answer or its button is gone
  the chip reads refused and Send is off (`composer_mode.js blocked`).
- **The send**: `send_turn.js` asks `armed()` before it reads the line for a route, so a typed `/model x` is the
  question's text. The line is the row's `command` with the turn's id, a newline, the text: `POST …/command` with
  `card: true`. The text and the chip go once chi web took it, not before; a failed send keeps both. Images are refused
  and stay. The page scrolls to the end, where the command's card comes.

## The two views and the list of edits

messages-edit P4b (the design: `~/.claude/plans/messages-edit.mockup.html`, sections 1 and 2;
[llm-context-edits.md](llm-context-edits.md), "The page"). The owner's page only (`edits_wiring.js` adds nothing
without `viewer.can("session_controls")`).

- **Everything** (a session opens with it) is the conversation as it happened, with no mark on a row: the old ✂
  mark of a reloaded row (`turn_html.js llmEditLine`) is drawn no more. The turn's own ✂ line stays; a tap opens
  the list at its first edit (`data-batch`, from the event's `batches`). A ✂ line that comes with no running turn (a
  plugin's change of the stored messages, announced between turns) is a line after the turn, as a hook's notice
  then: live (`stream_handlers.js`: `turnDom.notice` false, `showHookNotice`) and from a snapshot's between-turns
  entry (`cards_place.js placeSnapshotCards`).
- **The Model's view**: each edited item holds both forms (`llm_forms.js`: `.llm-form` beside the original, the
  item classed `llm-edited`, `llm-stub` for a one-line stub; an answer's rendered html stays the bubble's own
  children, as Everything's markdown rules want them); `llm_view.css` picks one by `body.llm-model`. A row the model
  doesn't get (`.llm-left`) is hidden; its step (`.gen.llm-left-step`, `llm_forms.js leftOutStep`) loses its
  thinking and text, and goes whole unless a ✂ line, a card or a steer sits in it. A dropped step that keeps its calls shows the replacement in place of its text, thinking and summary, with its tool rows kept. The turn's summary line and an outline's
  fold count what the model is sent ("1 step · 1 tool call · 1 step left out", "2 steps · 1 left out": `.llm-sum`,
  `sentWork`, `sentFoldText`). A copy button copies
  what the view shows (`copy.js bubbleCopyText`: the form). A stubbed long answer's fold row hides with its long
  form. `#llmViewLine` (outside `#history`, before it in `#stage`, in the conversation's column; a phone's wraps its
  links to a second line) says "Model's view · all N edits", with List and Everything.
- **A switch** is a class change (the reader's place kept, `reader_place.js`), no request. **Fresh rows**: rows
  drawn live carry no edit data, so the page notes each ✂ event (`llm_context_edited`; a `/edits restore|drop|apply`
  `command_ran` whose status is `ok`; never a snapshot's `replayed` one; a frame names no session: the stream is the
  open session's, closed in the step that selects another): after one, the switch to the Model's view, and a turn's end
  while it is on, call `resync({place})` first (the reader's place taken before the class moves the layout). With
  the view on and no turn running (a forget applied as the turn ends, a restore or drop), it reads again at once.
- **Refs**: drawn items carry `data-ref` (the show's `ref`, on every item since P4c); a finished turn's
  live prompt and answer get theirs from the tail read (`stampTurnRefs`).
- **The chip** (`edits_chip.js`, `BAR_ITEMS` `edits`, group setup after the working set's, `phone: "menu"`, the
  `#infoBar[data-folded~="edits"]` selector): `✂ N` with an edit in force, a bare ✂ with only chi's stubs, none
  otherwise; its dot: the count moved since the panel last showed the list (a session opens with none); `on` while
  the Model's view shows. Its numbers are `store.current.llmEdits` (`{count, stubs, waiting, session}`: the show's,
  then a `GET …/edits` after each ✂ event, guarded by `latest.js`). On a phone it is the ⋯ row "Edits · N".
- **The panel** (`edits_panel.js`, on `chip_popover.js`: a popover, a sheet on a phone): the switch, the totals, the
  turns newest first (the newest open; 12, then "Older turns…"), chi's stubs and the waiting edits as one line
  each, an opened edit's parts (a step by its first call's tool and title), Restore's cost (with the worker's
  `restore_cost` money at the model's price) and Restore (`/edits restore ID` through the page's `sendCommand`). On a
  phone the sheet has the More sheet's grip (`more-grip`).
  Read at each open, and again while open when the chip's count moves.

## Asking from the page, walking through the edits

messages-edit P4c (the design: `~/.claude/plans/messages-edit.mockup.html`, sections 3–5;
[llm-context-edits.md](llm-context-edits.md), "The page"). The owner's page only, as P4b's parts.

- **What the page names.** Every drawn item carries `data-ref` (the show's `ref`); a finished turn's live prompt
  and answer get theirs from the tail read (`session_view.js readTurnEnd` stamps both `#history` and the stage:
  a first turn's bubbles are still on the stage then). A tool row carries `data-tool-id` (`turn_block.js
  stampToolId`, from ToolRunner's started/completed `tool_id`; live and drawn rows alike). A live bubble before
  its tail read, a row of the running turn, and an older session's derived id (`e12.1`) have nothing to name.
- **The pill** (`edit_ask.js askTarget`, `pillWords`): the selection bar's `extra` (`annotate_bar.js`: the page's
  own last pill, after a separator; a docked bar's short label) on an answer, a message of yours or a tool row
  (`annotationSource`'s answer, user, tool; thinking and a step's narration get none). "Don't send to the model…"
  (phone: "Don't send…"); on an entry whose Model's view form names an edit (`shownEdit`: a bubble's `.llm-form`,
  a row's stub or `.llm-left`, never a dropped step's `.llm-added`) "Not sent: show the edit", which opens the list
  at that edit (`edits_panel.js open(…, {edit})`, the older turns shown when it is behind "Older turns…"). Rows
  and bubbles drawn before a ✂ event have no form: after one the page reads the list and asks it too
  (`notSentIndex`: each item's `ref` and `id`, and a step item's `ids`, every result of the step, from
  `LLMContextNotice`).
- **The question** (`createEditAsk`, on `chip_popover.js`: a popover at the selection's box, a sheet on a phone):
  the title by kind, a row's "this output" / "the whole step" (`step:t41`), the note, the cost line, Cancel and
  "Don't send" ("Don't send (after this turn)" while a turn runs). It shows at once with "counting…"; the dry run
  (`POST …/edits` `{ops, dry_run: true, client_id}`: chi web starts the worker) fills it with the worker's `cost`
  sentence, or a refusal's `why` (the button then disabled), or "Can't count: …". Its answers are `latest.js`
  guarded (a choice, a close). "Don't send" runs `/edits drop REF "NOTE"` (`dropLine`: the note quoted; `EditsCommand` reads a quoted word as the note, never a ref, so it stays the note
  even when it is one ref-like word) through the composer's command run: the command's line is drawn, and
  during a turn it waits with "queued: runs after this turn" (`commands.js`). The ✂ handling of P4b redraws.
- **The walk** (`edits_walk.js`): an opened edit's "Show in the conversation" (`edits_panel.js` `onShow`) closes
  the panel, shows the Model's view (its resync when stale), steps to that edit and rings its place (`llm-sel`).
  Step k is the edits numbered 1…k (`walkEdits`: the list's `order`); `applyStep` classes `llm-later` every form
  of a later edit (`data-order`), its bubble, a left-out step whose marks are all later, and a dropped step's
  note whose edits are all later (the list's id → order); `llm_view.css` keeps the original for them (its rules
  read `:not(.llm-later)`). chi's own stubs have no number: always applied. The place (`editPlace`): the part
  its form is in, else the row carrying its dropped step's note, else what its items name (`data-ref`,
  `data-tool-id`), else its turn's opening; it is opened as `refs.js showRow` opens a row (`ref:reveal`, then
  `history_reveal.js`). The pinned line (`walkLineTemplate`, drawn by `llm_view.js` while walking): "Model's view
  · after edit 12 of 37 · who, turn N · "note…"" (a phone: the first part), ‹ ›, List, Everything. While walking
  (`body.llm-walk`) the summaries' "left out" counts give way to the plain ones (they count the view as it is
  now). A redraw while walking is stepped again (a MutationObserver on `#history`'s children); a view chosen by
  hand, another session, ends it. A step is a class change: ~30 ms on a 2 MB session (Studio).

## While you were away

When the owner comes back after 45 minutes, one list over the conversation says what needs them, what they were in the
middle of, what finished and what still runs. chi web decides all of that ([web-push.md](web-push.md), While you were
away: the answer's fields); the page decides only how much of it is on the screen, and where.

| Module | |
|---|---|
| `away_wiring.js` | `wireAway`, made by app.js with `sessions`: makes and joins the rest, asks again a second after a listed session's event, opens a row's session (a finished one at the start of its last turn's answer, `reader_place.js`; one that failed or was stopped, or that a later turn follows, at the end) |
| `page_presence.js` | says when the page was last touched, which session is on view and whether it has unsent text; each report's answer brings the list. It ticks on an untouched page too while a list shows |
| `away_asks.js` | which answer counts: the newest, and an open's before a report's. A failed open goes again after the next report, a failed Close once, neither for another break's list, and no answer in ten seconds is a failure; null after a list is asked about once more (chi web answers a report so too when its file was busy); an older chi web (no `away` in the answer) is left alone |
| `away_model.js` | the words, ages, counts, which rows stay (pure) |
| `away_view.js`, `away.css` | `#away`, first in `#stage`: the list (`.away`), the line (`.aw-line`), "all seen" |
| `away_place.js` | the room for it |
| `hold_screen.js`, `press_guard.js` | the text stays; nothing is drawn under a finger |
| `open_address.js` | `?from=push`, `?from=away[&at=answer]` after a session's id: views.js reads it once and takes it out |

**One line or the list.** It starts as one line when a session was opened from it already (`opened`, so a reload, a second tab
and an iOS restart too), when the owner typed, sent or opened something on this page since they came back, when they had
scrolled up, or without room for three rows (the head and three rows: 160 px, 204 on a phone). Typing, sending and opening
fold it. A tap on the line opens it whatever the reason was. An open list that loses its room (a running answer grows over it)
is the line, or nothing, until the room is back, and then open again; one that came without room stays the line. A new break starts anew.

**What counts as an open** (`view.opened`): a card, a row, a link, an address that changed, one with `from`, a line chi web
took (`send_turn.js sent`, a typed command too). A page's own load opens nothing, and neither does a tap on the card of the
session on view. A session a continue opened is told of with `touch: false`.

**Rows** only leave once the list is fixed (the first touch): a running one that ends stays in its place and says so; one that
is new is counted in the line and there at the next unfolding. An opened one leaves at once, before chi web's answer; one that
needs the owner stays until it no longer waits.

**All seen** is said where the last counted row left by an open or a send here, or by a line in the session on view on a page
touched in the last minute; when the last ones were questions, now answered, the line just goes. It stays until the next open, send or Close. Other pages just drop the line.

**Height.** At most 56% of the stage (58% on a phone), and never more than leaves the conversation 160 px over the message
box and what floats over it (`--dock-h`: an open question, a running turn); opened by hand it may take those 160 px down to
the size of three rows. The one line leaves the
conversation 80 px, so it is there with most open questions and approvals too; without that it is hidden (a phone's
keyboard, an approval that fills a small phone). The start page has no conversation: the
list hangs from `#center` over the free space, to 12 px above the message box, and scrolls inside. `--aw-room` on `#away` is
that room.

**The text doesn't move.** Every change of its height goes through `holdScreen`, which reads the history's place before it
and writes it after, whole, moved by as much as the box's top edge (its height may change for another reason in the same
frame, a running turn's reserve gone, or not at all at its least height); an eased follow that is running is told how far it moved (`data-following`). A conversation
shorter than its box can't scroll and moves down. The message box, the cards and the focus are never touched: a mouse press on
the list keeps the focus where it was, and only a keyboard's moves: to the first row that came, after
Close to the message box.

**Between press and release nothing is drawn** (`press_guard.js`), a touch's late click included.

## Stale answers

The page switches sessions, reopens a popover or asks again while a fetch is out. An answer for the old ask must be
dropped. **`latest.js`** is the guard:

- `stillOn(get, at = get())`: `() => true` while `get()` is still `at`. For a one-off read about the open session
  (`const still = stillOn(openId); … await …; if (!still()) return;`). app.js has `openId = () => store.selected`.
- `createLatest(get)`: `begin()` gives a guard that also goes stale when a newer ask begins; `drop()` makes every
  ask out stale (a close, a reset). For a list that is re-read.

On it: `stats_command.js` (`/stats` for a session no longer open draws nothing), `running_wiring.js` (a read of what runs: another session, or a read after a Stop, drops the one out), `context_chips.js`, `peer_data.js`, `project_picker.js`, `participants_feed.js` (`load`), `cards_place.js`
(`refreshCardBodies`), `stream_handlers.js` (`answer_display`), `working_set_view.js` (`fetchServer`), `ws_peek.js` and `ws_reader.js` (an item's timeline), the
turn-end re-reads (`session_view.js` `readTurnEnd`, app.js's `refreshTimingFromSession`, `mergeTurnTiming`) and app.js's init-row timers. Still by hand
(the id decides more than "drop it"): `session_sync.js` `resync`/`retryResync` (the re-read budget, `resyncAgain`), the stream's
close, `session_actions.js` (a continue opens another session on purpose), `send_turn.js` (a failure for another
session becomes a toast; the drafts it writes are by the key it started in: The drafts). A new await in a component
uses `latest.js`.

## API clients

- `data.js api(path, opts)`: the owner page's. Throws an `Error` with the server's words, `.status`, `.code` (the
  server's error code: match on it, never on the words) and `.body`; a signed-out proxy answer (401, a redirect,
  HTML) or a fetch that fails on a sign-in redirect reports to `auth_lost.js` (`onAuthLost`, set by app.js).
  `cantText(what, error)` is the toast.
- `method_api.js methodApi(method, path, body)`: the same, as `notifications.js` and `push_devices.js` call it.
- A participant's page uses `data.js api` too: a 401 (their link ended) goes to `participant_main.js linkEnded`
  (`onAuthLost` set again by app.js), never the owner's signed-out banner.

## Compressed answers

`App#call` passes every answer through `Web::Compression`: a GET or HEAD answer of 4 KB or more in JSON, JS, CSS or HTML
goes out gzipped when the request's `Accept-Encoding` takes it (`Vary`, the new `Content-Length`, a weak `ETag`: a file is the
same whichever way it was sent). No route does it itself. Streams, images and anything already encoded stay as they are.
A client that doesn't ask (curl) gets the plain bytes. `chi --remote` does ask, as Ruby's `Net::HTTP` sends
`Accept-Encoding` by itself, and unpacks it by itself too.

- **Loopback isn't left out**: Tailscale Serve and an auth proxy reach chi web from 127.0.0.1. So the level is the
  cheapest one, about 10 ms for 1.6 MB and 0.3 ms for 50 KB (M5); a whole first load of the page's files costs about 25 ms.
- **What a length can tell (BREACH)**: a compressed length leaks a secret to someone who can do three things at once: put
  text into the same answer as the secret, make the browser read it again and again with new text, and see the encrypted
  sizes. chi web's tokens are in cookies and headers, never in the body of a GET; the answers that hand out a new token or link are
  POSTs, which aren't compressed. Another website can't make the browser read `/api/*` (`App#cross_site?`), and the page itself echoes
  only folders that exist. One person could come close to all three: a participant, whose messages lie beside the
  owner's tool outputs. So the answers under `/api/sessions/:id` of a session with an invite that still works aren't
  compressed (`App#compressed`), for the owner and for them.
- **What stays**: a feed or a web page the agent reads also brings text from outside into a session, beside tool outputs. Its
  author would need to see the owner's traffic too, and has no say in when the page reads; accepted.
- A new GET whose body holds a credential beside text from outside belongs in that exception.

## Streams

| Stream | Opened by | Lifecycle |
|---|---|---|
| The hub, `GET /api/events` (`data.js openEvents`) | app.js `openSessionEvents` (scoped by `?dir`) | `snapshot` then `session` / `session_gone` → `applySessionEvent` → `allSessions`; `pages` (and every snapshot after the first) → `pages_wiring.js` reads the list of pages again; EventSource reconnects itself (a fresh snapshot); `onClosed` (a proxy sign-in on reconnect): probe, reopen after `EVENTS_REOPEN_MS` |
| A second hub stream, unscoped | `notifications.js` (`allEvents`) on a project's page | the Home Screen app's device tidy-up across projects |
| The open session, `GET /api/sessions/:id/stream?from_seq=` (`data.js openStream`) | `session_sync.js` `startStream` from `store.current.streamSeq` | events → `stream_handlers.js`. It closes itself on an error: the page reconnects, not the browser (EventSource's own retry would send its Last-Event-ID forever to a proxy that closes without a 503, and the offline chip would never show). An error once it opened (the response came, or an event) is a drop: the owner's page opens a new stream from the last event it handled (`streamDropped`; the handle's `lastEventId`, seeded only with a real `<seq>-<epoch>` id), with no re-read and nothing on the page changed. The Bridge replays what came after, or answers a cursor it can't replay (another worker, behind its ring: a running turn's chunks fill the 256 events fast) with a `reset`, whose handler re-reads. A retry refused before it opened (no worker, an old secret, no network yet) re-reads at once; one that drops again with nothing in between (no event, open under 10 s) re-reads too. A participant's page does the same from their audience's cursor (the show's `last_event_id` is the audience's `<seq>-<epoch>`); its `turn_settled` (a finished turn whose saved items differ from what streamed) and a no-cursor join's `snapshot` frame re-read. A stream with no cursor re-reads as before. Any re-read is `resync`: a fresh render, the reader's place kept (`reader_place.js`; `workerGone` takes it before its end line scrolls), and a new stream from its cursor, at once when the stream had delivered, else after `STREAM_RETRY_MS`. Meanwhile a turn the stage holds reads "reconnecting…" (Quiet, under Frames), and the Bridge's `: ping` is invisible to the page. A re-read that can't reach chi web keeps the history it drew (`resync_reach.js`): the session bar's status chip says "retrying" while `retryResync` tries, "offline" once the tries ran out (`store.current.reach`; short words that fit the chip's reserved width, the full words in its tooltip), but only while no turn runs: during a turn the stage's "reconnecting…" is the one signal (on a phone the bar can hide its status) and the chip keeps the turn's word, and any hub event for the session then re-reads it (`followSelectedSession`); the next drawn re-read clears it. Only a first load (select's "Loading…") shows the error in the history |

A new event type is a handler in `stream_handlers.js`; the participant view spec makes it decide `EVENTS` or `DROPPED`,
and checks that every type in `EVENTS` has a handler there or in `participant_main.js` (a participant's page opens
the same stream, filtered).

## Storage keys

Through `storage.js` (`readStored`/`writeStored`: storage can throw, a missing value is the default), except
`notifications.js`, which takes an injected storage for its specs. Per-browser choices only: never anything that must
reach another device or the server.

| Key | Module | What |
|---|---|---|
| `chi_model`, `chi_model_recent` | `model_pick.js`, `model_picker.js`, `start_page.js` | the start page's model and its recent list |
| `chi_composer_collapsed:<session>` | `composer_grip.js` (through `session_prefs.js`) | the session's composer folded (a card's text field folds it for the time it has the focus on a narrow or touch screen, `composer_grip.js watchCardField`, on top of this and of the visit's state: neither is written) |
| `chi_composer_floor:<session>` | `composer_grip.js`, `composer_mount.js` (through `session_prefs.js`) | the session's composer's dragged height (the start page's: in memory) |
| `chi_strip_hidden` (`chi_zen`: the old name, read once) | `strip_hidden.js` | the session strip hidden |
| `chi_stage_collapsed:<session>` | `stage_asking.js` (through `session_prefs.js`) | the session's stage collapsed or opened by hand (not written from the asking form, whose fold is that question's only); none: the page's default, `<body data-stage-collapsed="1">` (`web.stage_collapsed`), else open |
| `chi_working_set_collapsed:<session>` | `working_set_rail.js` (through `session_prefs.js`) | the session's working set rail collapsed |
| `chi_ws_sections_folded:<session>` | `working_set_view.js` (through `session_prefs.js`; the key is `ws_sections.js WS_SECTION_FOLD`) | the working-set list's sections folded by hand, a JSON list of keys (`start`, `read`, `talk`); none stored: `start` folded (a stored `[]` is all open) |
| `chi_markdown_tip_dismissed` | `markdown_tip.js` | the markdown tip dismissed |
| `chi_update_available_shown` | `version_notices.js` | update notices already shown |
| `chi_notify`, `chi_push_device` | `notifications.js` (an injected storage) | the bell's state, this device's push id |
| `chi_composer_draft:<session>` | `drafts.js` (through `session_prefs.js`; the key is `draft_keys.js COMPOSER_DRAFT`) | the session's composer draft's text (none while empty; its images are never stored) |
| `chi_draft_id:<session>` | `drafts.js` (through `session_prefs.js`; the key is `draft_id_key.js DRAFT_ID`) | the id the saved draft's text was sent with, when that send failed (JSON: id, text, what was sent, the armed Verify or Revise) |
| `chi_unanswered:<id>` | `unanswered.js` | a line sent and not answered yet (JSON: its session, the request, the draft's text, the time); gone at its answer or the next page load; outside the sweep |
| `chi_message_action:<session>` | `message_actions.js` (through `session_prefs.js`; the key is `message_action_key.js MESSAGE_ACTION`) | the bundle's button armed in the session's composer (JSON: its key, the answer's turn, its first line); none: nothing armed |
| `chi_start_draft` | `drafts.js` (`draft_keys.js START_DRAFT`) | the start page's draft's text, one per browser; outside the sweep |
| `chi_llm_view:<session>` | `llm_view.js` (through `session_prefs.js`; the key is `llm_view_key.js LLM_VIEW`) | the session's conversation view: `model` for the Model's view; none: Everything (messages-edit P4b) |
| `chi_answer_fold:<session>` | `answer_fold.js`, `agent_runs.js` (the `open` list), `revise_stack.js` | the answers and long prompts (`<turn id>:prompt`) folded by hand, the delegate reports, agents' openings (`<turn id>:prompt`) and peer answers (`peer:<name>#<serial>`, else `peer@<opening id>`) opened by hand (its `open` list), and the Revise stubs unfolded by hand (`stub:<turn id>`) (swept with the session list) |

**A session's view settings** (`session_prefs.js`): the five `<key>:<session>` view keys above, the composer's
draft, its armed button and the conversation's view (the fifth's name is defined in `ws_sections.js`, the draft's in `draft_keys.js`,
the button's in `message_action_key.js`, the view's in `llm_view_key.js`, new modules, so
`session_prefs.js` exports nothing new: the mixed-cache rule). `read(key, session)` is the
session's own value, else the page's default (only the stage fold has one: `web.stage_collapsed` on `<body>`), else
the module's; `write(key, session, value)` writes the session's key only; with no session (the start page) the value
stays in memory until a reload. Each module reads its value again when a session's view is drawn (`session_view.js
applyPrefs`: at the end of `forgetSession`, so on a select once the new session is set, and at the start of each
`renderSessionView`): `stage_view.js applyPrefs` (the stage's fold, `stage_asking.js reloadChoice`, and the rail's),
`composer_mount.js applyPrefs` (the floor; the fold is read at each call). The list's section folds are read at each draw. One sweep for the six
(`sweepSessionPrefs`, app.js `sweepFoldsOnce`, next to `sweepAnswerFolds`): only on an unscoped, non-empty list, since these keys
hold no project root. The old page-wide keys (`chi_stage_collapsed`, `chi_composer_floor`, `chi_composer_collapsed`,
`chi_working_set_collapsed`, no `:<session>`) are no longer read or written, and left in storage as they were.

sessionStorage (this tab only, `storage.js` `readSession`/`writeSession`/`removeSession`, guarded the same way):
`chi_client_id` (`turn_events.js`: this tab's client id, kept over a reload mid-turn),
`chi_asking_fold:<session>` (`stage_waiting.js`: the docked card the user folded and how many cards waited at the
fold, so a reload or a resync mid-turn draws the asking form as they left it; removed by `stage_waiting.js` alone:
`settle` with `done` for that card, the fold dropping, the hand-off's `clearFold`, and `session_sync.js select` leaving
the session),
`chi.authReloadAt` (`auth_lost.js`: one automatic reload a minute), and `chi_stage_probe` (`stage_probe.js`: the
perf probe on for this tab, from `?stage_probe=1`).
