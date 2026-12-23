# Audiences

An **audience** is someone other than the owner who gets their own projected, gated copy of a session from its
worker's Bridge, never the owner's stream. The Bridge serves it on its own routes, from its own log (its own seqs,
epoch, ring and fold). Code: `lib/samagotchi/bridge/audiences.rb` (the registry and the contract),
`bridge/audience.rb` (one attached instance), `bridge/audience_feed.rb`, `bridge/audience_gate.rb`,
`bridge/audience_routes.rb` (the routes, mixed into `Bridge`). The owner's stream, routes and bytes don't change
(spec/bridge/audience_seam_spec.rb checks that the bytes are identical).

Status: the seam is built, and every worker registers one audience, the **participant audience** (below), which
chi web serves participants from (chi web's side, below), and which keeps each viewer's view on disk. With nothing registered a
Bridge pays nothing: no subscriber on the owner's log, no thread, no `audiences` key in bridge.json. With an audience
registered but nobody asking, it pays nothing either: instances attach at a viewer's first ask, never ahead of one
(a backfill of the whole history no reader asked for would cost the owner's CPU), and the idle tick only detaches.

## The invariant

A non-owner never gets the owner's raw stream, snapshot or session files, nor a Bridge error's `detail`. An audience
route that can't serve the request answers **404 `{"error":"no_audience"}`**. It never falls back to the owner's
branch. The type allowlist and the redaction run **before** an event enters the audience's log, so its ring, fold,
snapshot and turn sink hold only allowed, redacted data. Resets are never ringed: a reset is the writer's frame (a
cursor from another epoch, or one behind the ring), never an event in the log.

## The contract (`Bridge::Audiences::Registration`)

| Field | Meaning |
|---|---|
| `name`, `version` | Key and route segment (`/\A[a-z][a-z0-9_]*\z/`, `WorkerSidecar::AUDIENCE_NAME`). An Integer version. bridge.json carries `audiences: {name => version}` (`WorkerSidecar#audiences`): omitted when none, and read as `{}` when it is absent or not that shape. |
| `per_viewer` | One instance per viewer key (default), or one shared by every viewer. A shared instance asks `active` with nil (does the audience serve anyone now?), so revoking one viewer only refuses that viewer's next ask: a stream they already hold keeps running until the whole audience goes inactive. |
| `role` | An opaque Symbol naming the role it serves. P1 resolves no privileges. |
| `interest` | The owner event types (Strings) its feed takes, or `:all`. `turn_started`, the turn ends and `answer_display` are always added (`REQUIRED_INTEREST`): settling needs them. |
| `outputs` | The types the gate lets into its log. Anything else is dropped. `turn_settled` is always allowed; `reset` and `snapshot` never are (registering them raises). |
| `viewers` | `-> { [viewer keys] }`: whom it serves now (the seam attaches none of them ahead of an ask). |
| `active` | `->(viewer) { true/false }`. Cheap: asked on the tick (for attached instances), at every ask, and about once a `poll_interval` by the instance's thread. |
| `viewer_valid` | `->(viewer) { true/false }`: whether a route's `viewer` has a valid shape. |
| `projector` | `->(viewer) { obj }`, where `obj#event(event) -> [events]` and `obj#turn_items(messages) -> [items]`, and optionally `obj#turn_drawing(messages, range, items) -> Hash` (below). Built anew for each generation. |
| `fold` | `-> { obj }`, where `obj` has `#apply(event)`, `#items`, `#state` (a Hash), `#settle(turn_id, items)` and `#turn(turn_id)`; with a drawing projector, `#settle(turn_id, items, drawing:)` and `#drawings` (a Hash). It is the only source for the snapshot and the turn sink. |
| `secrets` | `-> { [String] }`: the owner's literals the gate redacts (the worker injects them; a stub in specs). |
| `persist` | `false` (none), or `->(viewer, items, drawings) {}`: a copy of the fold's `items` and `drawings` (`{}` for a fold without them), taken under the audience log's lock and handed over outside it on the instance's thread, after each **complete** backfill, once the feed is drained (the ring slice and the events since the attach go first, so an ask answered as the backfill ends never waits on a disk write; on an idle session that is the next `poll_interval`, about 1 s after the attach; a backfill a detach cut short, or a generation a poisoning replaced, hands over nothing) and after **every** settle (a turn that kept what streamed included). A raise is one `Degrade` line (`audience_persist_failed`) and never touches the live view (no poison). A slow or hanging one holds the instance's thread: the owner never waits on it, but its feed may overflow (a poison, then a strike-out) and `Bridge#stop` waits up to 1 s for it. |
| `holds_worker` | Whether its streams and requests count as the owner's do (below). |
| `sinks` | Some of `%i[stream snapshot turn]`. |
| `seed` | `nil`, or `->(viewer, owner) { Hash }`: what the session is doing as an instance attaches (below); with a `filter`, `owner` is what the filter made of it. |
| `filter` | `nil`, or `->(viewer) { obj }`: core's input filter (below), a constructor only, built with the projector. |
| `cwd` | The session's folder (`nil`: none): the text guard's and the gate's `Redact` show paths in it relative. |

The registry is `Audiences#register` / `#fetch` / `#to_sidecar`. The Worker passes it in as
`Bridge.new(audiences:)`; the default is an empty registry. `Audiences.new(poll_interval:, feed_capacity:)` defaults
to 1 s and 1024.

Optional methods the seam uses when a projector or fold has them: `fold#same?(key, items)` (whether a settle changes
what the turn shows: no `turn_settled` then; without it, `fold.turn(key) == items`), `fold#retain(ids)` (after
each settle, the `TurnRanges` ids the messages hold now: a finished turn they no longer hold, a rolled-back one or one
that kept nothing, leaves the fold, with a `turn_settled` for it), `fold#seed(value)` and `projector#seed(value)`.

A projector with `#turn_drawing(messages, range, items)` draws each finished turn: after `turn_items` in the backfill
and in each settle (outside the log's lock there), with the full messages, the turn's `TurnRanges` range and its gated
items. Its Hash goes through the gate (`AudienceGate#drawing`: redacted, ≤ 4 MB as JSON, the turn's cap) into
`fold#settle(key, items, drawing:)`; the snapshot answers `drawings` (the fold's `#drawings`, not on a stream's join
frame) and `persist` gets them. A raise is one `Degrade` line (`audience_turn_drawing_failed`) and that turn has no
drawing, never a poison. A turn that kept what streamed (no range, no items) is drawn by none.

## The core stages

Whatever projector is registered, `Bridge::AudiencePipeline` (`bridge/audience_pipeline.rb`, one per generation, pure:
no Bridge, no thread, no lock) runs it between core's stages, so the projector decides how the audience's copy looks
and core decides that nothing secret or owner-only passes:

1. **Input filter** (the registration's `filter`, core's: the participant audience's is `ParticipantInput`). The
   projector gets only what it passed: `#event(event)` (nil: the projector gets nothing for that owner event),
   `#turn_items(messages)`, `#turn_drawing(messages, range, items)` (what the projector's `turn_drawing` gets in place of
   `messages`) and `#seed(owner)` (what the registration's `seed` gets). Without one (the toy), the inputs as they are.
2. **Projector** (the registration's).
3. **Text guard** (`Bridge::AudienceTextGuard`): the reply's text, which reaches it unredacted (a `generation_chunk`'s
   `text`, an assistant item's `content`, a drawing's chunk `text`): in the stream, held by whole lines (a secret over
   two chunks redacted as one) and a private key block withheld from its BEGIN line to its END line (left open, to the
   turn's end); blind (every chunk withheld) from the attach to the first turn boundary, and from a `snapshot` or
   `reset`. Its boundaries are the **owner's** event types (a held line goes out before a tool call, the turn's end,
   a question; the key state resets at a turn's start or end), whatever the filter or the projector made of them. A
   turn's items and a drawing's events have a key block withheld across their texts (`Web::KeyGuard`, a turn's
   opening resetting it). It redacts what it lets go (`Redact` with the session's folder and the owner's secrets).
   The reply's text must reach it unredacted: a `Redact` first would take a BEGIN line with the rest of its text
   (`Redact::PRIVATE_KEY` runs to the text's end), and the block's second half would carry no BEGIN for it to see.
4. **Never-list** (`Bridge::AudienceNeverList`): owner-only fields (cost, model, tokens, thinking, tool arguments and
   output, prompt parts…, `KEYS`) taken out by exact name at any depth of every event, item, drawing and seed. A
   projector's bug, never the audience's end: one `audience_owner_field_stripped` log line per field and instance.
5. **Gate** (`AudienceGate`, below).

So the fold, the snapshot, the turn sink and the view on disk hold only what passed all five. A raise in any stage is
a poison (an event) or a degrade (a turn's items, its drawing, the seed), as before. spec/bridge/audience_pipeline_spec.rb
runs the stages with the toy's pass-through projector; spec/bridge/audience_seam_spec.rb checks a key block and
owner-only fields the toy emits never reach a stream, snapshot, turn sink or `persist`, and a filter's drops.

## How events flow

```
owner event log ──notify (under its lock)──► the owner's observers and writers (unchanged)
        └─► AudienceFeed (one per instance: a type check and a push, on the turn's thread)
                 ▼  the instance's thread (pop with a timeout)
            ClientEvent.project → JSON round trip → filter#event → projector#event
                 ▼
            AudienceTextGuard (by the owner's event type) → AudienceNeverList
                 ▼
            AudienceGate: type in outputs (else drop), owner event_seq/event_id removed,
                          Redact.deep with the secrets, ≤ 256 KB as JSON (else drop + degrade)
                 ▼
            the generation's log (SessionObserver: its own seqs)
                 ├─► ring (RingBuffer 256)   ├─► fold   └─► SSEWriter per stream (project: identity)
```

- **Feed** (`AudienceFeed`). Its queue is bounded. An overflow sets a **sticky** gap flag, which only `#reset!`
  clears (`BoundedQueue`'s flag clears itself), and a failure in `#call` sets it too. At a turn's end and at
  `answer_display`, the item also carries the session's messages: the array itself, O(1) (messages are replace-only,
  `ENGINE_CALLS[:session]`). An enqueue costs about 0.4 µs for a type it takes and 0.08 µs for one it doesn't.
- **Settle.** At each turn's end the instance reads the turn again: `kept_from...kept_to` of the messages its end
  carried, through `projector#turn_items`, then the gate (`AudienceGate#items`, ≤ 4 MB). The result goes into the fold
  under the turn's key, and a `{type: :turn_settled, turn_id: key}` event follows when the items differ from
  `fold.turn(key)` before the settle. A client then pulls the turn sink with that key or rereads the snapshot. The key
  is the `TurnRanges` id of the range starting at `kept_from` (the end event's `turn_id`, but `<id>~<from>` for a
  Continue's second range of the same turn), the same id a backfill gives it, so a poisoning's backfill rebuilds the
  same fold. That costs one `TurnRanges.of` over the messages per settle. A turn is read from its opening when that
  sits before the range (a wake turn's note, which `TurnRanges` keeps outside), so `turn_items` sees how it opened.
  - The items and the drawing are made first, then the end event and the settle go into the log and the fold in one
    hold of the audience log: a snapshot that shows the turn ended has its settled items and its drawing. Nothing
    announces a drawing that comes later (`turn_settled` is about the items), so a page loaded in between would draw
    the turn as plain rows until its next read.
  - An end that says `display_pending` is settled at once too, and again at its `answer_display` when that carries
    other messages (the answer with its display). An `answer_display` after no such end (the instance attached or
    poisoned between the end and the display) settles the last turn of the messages it carries: the display always
    goes on the last message.
  - The streamed items stay, with one debug line, when the end names no kept range or when `turn_items` is empty,
    raises or doesn't fit.
- **No time budget.** A call into the audience's code that raises poisons the instance (or, for `turn_items` and the
  seed, degrades); one that is slow only delays the audience. The owner's turn never waits on any of it: the feed
  only pushes, and the idle tick never joins an instance's thread. The instance's thread runs at priority -1, below
  the owner's threads it shares the GVL with. (A `Timeout` cut was tried and dropped: the audience's own inner
  rescues swallow it, so it was no real limit and could leave a projector half-updated without a poison.)
- **Generation** (`Audience::Generation`: epoch, log, ring, fold, ready latch, writers). It is swapped under the
  instance's mutex. A writer is built from one generation and registered with it in the same hold, so it never mixes
  two.

## Lifecycle

- **Attach** (`Audiences#attach`, idempotent). The instance subscribes the feed and takes the messages in one hold of
  the owner's log, so no event falls between the two. Its thread **backfills** every finished turn
  (`TurnRanges.of`, `turn_items`, then the gate and `fold.settle`) before its first event, then opens `ready`. A turn
  running at attach is taken from the owner's ring in the same hold that subscribes the feed: its events since the
  last `turn_started` (`Bridge#audience_running_turn`, `RingBuffer#since_last`; none when a turn end follows it) go
  into the feed first, so the projector watches the turn from its start (a key block begun before the attach is
  still withheld). What the feed holds at the seed (that slice, any event since the attach) is handled after the
  seed and before `ready` opens, so a first read mid-turn holds the turn so far at its seq (never a blind start the
  stream then starts again; the read waits for that projection, within `READY_SECONDS`). When the ring no longer holds that start, the turn streams blind and is settled at its end. A
  raise there degrades (`audience_running_turn_failed`) to blind, and so does a slice whose `turn_started` isn't the
  running turn's (`TurnAccumulator#running_turn_id`, an id read without a copy). A poison's new generation takes no ring slice. After the backfill comes the **seed**: the
  registration's `seed` gets the Bridge's copy of its turn state (`Bridge#audience_owner_turn`: `current_turn`,
  `queued`, `pending_question`, `continue_offer`, each a copy under the accumulator's or the desk's own lock, never the
  owner's log's), on the instance's thread, after the feed subscribed; its value goes through the gate
  (`AudienceGate#value`) to `fold#seed` and `projector#seed`. The events the feed holds since the subscribe come after
  it and override it, so it converges. Attaching happens only on a route ask (stream, snapshot, turn) while the viewer
  is `active` (mid-turn too), never ahead of one: an active grant nobody reads costs no backfill, subscriber or
  thread. An ask waits up to `READY_SECONDS` (10 s) for the backfill.
- **Detach.** The feed is unsubscribed, the thread stops (joined for up to 1 s; a backfill stops at its next turn),
  the writers `close!` (the previous generation's too, mid-poison), the backfill latch opens (a waiting ask returns
  at once) and the generation is dropped. This happens:
  - on the worker's idle tick (`Bridge#audiences_tick`, beside the participant gate's watch in `Worker#idle_pass`)
    when the viewer is no longer active (never joined there: the tick runs on the worker's loop);
  - at an ask for a viewer that is no longer active;
  - from the instance's own thread when `active?` turns false or the Bridge stops (a mid-turn revoke is noticed
    within about one `poll_interval`);
  - at `Bridge#stop`, which signals every instance first and then joins them.
- **Reload.** The Engine swaps the bundle's declarations, then the worker builds the new registrations and replaces
  the touched names under the registry lock. It clears their strikes and detaches their instances outside the lock
  without joining or waiting on the attach lock. A reconnect attaches to the new registration, backfills on its own
  thread and gets a reset for the old epoch. An attach overtaken between its registration fetch and insertion is
  detached instead of inserted. When names or contract versions change, the Bridge rewrites its sidecar, retaining
  its original start time and epoch.
- **Poison.** A feed gap, or a raise in the projector, gate or fold, starts a **new generation**:
  - a fresh attach point: the instance takes the owner's lock a **second time** (attach is the first), for one hold
    that clears the feed's queue (at most `feed_capacity`, 1024, items) and takes the messages reference. Then come a
    new epoch, log, ring, fold and projector (the projector and fold are built before the swap, so a raising factory
    detaches with the old writers closed), and the history is backfilled again;
  - the old writers `close!`. Their clients reconnect with the old epoch's cursor and get a `reset` from the new fold;
  - one `Degrade` line (`audience_poisoned`).

  Three poisonings within 60 s detach the instance, which stays unattachable for 60 s (`audience_struck_out`).
- **Lock order.** The owner's lock is never taken while the audience log's is held. The fold is touched only with the
  audience log held (settle, snapshot, the turn sink, the writers' frames). A slow audience client can't make a turn
  wait: the feed only pushes.

## Routes (`Bridge::AudienceRoutes`)

These are matched (`AUDIENCE_PATH`) in `Bridge#handle_connection` after the browser, proxy and secret refusals, and
before `route_for`. `ROUTES` doesn't name them, so a Bridge older than this answers 404 `not_found`.

- `GET /session/:id/audience/<name>/stream?viewer=…[&from_seq=<seq>-<epoch>]` (or `Last-Event-ID`): an SSE stream of
  the audience's log.
  - With no cursor it joins with a `snapshot` frame: `{snapshot: {items:, event_seq:, event_id:},
    session_state_snapshot: fold.state}`, from the fold only, never `Bridge#snapshot`, `#snapshot_frame` or
    `Engine#session_state_snapshot`.
  - A cursor of the current epoch replays from the ring; one behind the ring, or from another epoch, gets a `reset`
    frame built the same way.
  - It is not an answering request (`bridge_answering` false), like the owner's stream.
- `GET …/snapshot?viewer=…` → `{items:, state:, event_seq:, event_id:}`, and `drawings:` for a fold that has them,
  taken under the audience log's lock.
- `GET …/turn?viewer=…&turn_id=…` → `{turn_id:, items:, event_seq:, event_id:}`, or 404 `unknown_turn` when the fold
  has no such turn (not `no_audience`: P2's client must handle it, a turn it named that this generation doesn't hold).

The query is read strictly (`URI.decode_www_form`, no `Degrade` fallback). Each of the following is
**404 `no_audience`**:

- an unknown audience or session, or a method other than GET;
- a key given twice, or a query that doesn't decode;
- a missing or invalid `viewer`, or one that isn't active;
- a cursor that isn't `<seq>-<epoch>` (a plain seq would replay against the wrong log);
- a turn sink without `turn_id`;
- an instance that isn't ready in time.

A failure answers 500 `{error: "audience_error"}` and is logged (`audience_route_failed`). No route ever sends a
`detail`, and `?raw=` means nothing here.

`holds_worker: true` counts an audience's stream the way an owner's stream is counted (`Bridge#counting_stream`), and
counts its requests as client activity (`note_client_activity`). The stream counts feed `open_streams`,
`streams_served`, the idle exit, a scratch worker and a schedule's busy check. With `false`, none of these apply.

## The plugin seam (`chi.audience`)

A bundle draws an audience with `chi.audience(name, contract:, interest:, outputs:, projector:, fold:, seed:)`
(docs/plugins.md; experimental). It gives only the presentation: the projector, the fold and the seed. The rest is
core's, so a bundle can't widen what an audience gets:

- **The contract** (`Bridge::AudienceContract`, `bridge/audience_contract.rb`, light: no Bridge): `VERSION` (1),
  `INTEREST` (the owner event types a projector may read), `OUTPUTS` (the types it may emit: those the page draws)
  and `REPLY_TEXT` (where the text guard reads a reply's text: a `generation_chunk`'s `text`, an assistant item's
  `content`, a drawing's chunk `text`; reply text anywhere else gets only the gate's `Redact`, which can't see a key
  block split over two texts). A declaration's lists must be subsets, its `contract` equal: else a load error
  naming the bundle (`Declaration.build`), so that declaration is never registered: bridge.json doesn't list the
  audience, the worker refuses its role's turns (`WorkerParticipantGate#refusal` "unavailable") and chi web refuses
  its readers as for an older worker. Core has no audience of its own to fall back on.
  spec/bridge/audience_contract_spec.rb pins the lists; a change to one, or to a listed owner event's shape, bumps
  `VERSION` with the shipped bundle.
- **The role** (`AudienceRoles`, `audience_roles.rb`): the audience's name must be one a role reads
  (`Web::AudienceRef::BY_ROLE`, the inverse), and that role must have a core input filter (`AudienceRoles::FILTERS`):
  else a load error. A bundle passes no role and no who-field (`filter:`, `secrets:`, `persist:`… are unknown
  keywords). `AudienceRoles.registration(declaration, env)` builds the `Registration`: the bundle's three
  factories, and for its role the viewers, `active`, `viewer_valid`, the input filter, `persist`,
  `holds_worker`, plus the session's `secrets` and `cwd` (`Env`: what the worker gives).
- **Where they live**: `Plugin::Api#audience` stages a checked `Declaration`; at commit it goes into the Engine's
  `audience_declarations` (`AudienceContract::Declared`: another bundle's name is a load error, the same bundle again
  replaces its own). `Worker#audiences` registers each with core's who-fields, and only those: without the
  participants bundle (or with plugins off) a worker serves no participant audience. One that fails to register is
  one log line (`audience_register_failed`) and leaves the others; `Worker#participant_audience_served?` reads the
  registry for the participant gate.
- **The harness** (`Samagotchi::Testing::Audience`, `Bundle#audience(role)`): the same registration and
  `AudiencePipeline` with no Bridge, the owner's events through `ClientEvent` and a JSON round trip as an instance
  takes them, and `#probe` (`Testing::AudienceProbes`: key blocks over chunks and over a turn's replies, the
  owner's secret over chunks, a tool's arguments and output, each with text it must show).
  spec/samagotchi/testing/audience_spec.rb runs it on the participants bundle's audience and on rogue projectors; the
  bundle's own spec/audience_spec.rb runs every probe through `bundle.audience(:participant)`. It covers
  no drawings, mid-turn join or poison (the Bridge-level specs do).

## The participant audience

The participants bundle's (`lib/samagotchi/bundles/participants/`, opt-in: `chi bundle install participants`;
docs/bundles.md): its `plugin.rb` declares it (`chi.audience "participant"`), its parts `projector.rb` and `fold.rb`
hold the projector and fold (`Plugin::Projector`, `Plugin::Fold`, in each load's own namespace: nothing in core names
them); `Worker#audiences` registers it: name
`participant`, contract 1 (bridge.json's version), one instance per grant id (`p_<hex8>`,
`AudienceRoles::PARTICIPANT_VIEWER` == `Grants::ID_RE`), role `:participant` (core's), `holds_worker: true`. Its
viewers and `active` are a worker-owned `ParticipantsWatch` (`participants.json`, stat-cached). Its secrets are chi
web's token and loopback cookie (`Web::Token::Source`, re-read on rotation).

- **Input filter** (`ParticipantInput`, core's): each owner event through `ParticipantView.event` (the allowlist;
  the reply's text unredacted, for the text guard). A `turn_started` of the viewer's own turn also carries its
  `enqueued_id` (the fold's queue lets it go); a turn no person sent is remembered as automatic; the viewer's own
  enqueued ids (from their `turn_enqueued`s and the seed) name their `turn_dequeued`. `turn_items(messages)` builds
  the turn's display in the worker (`ParticipantTurns.display`: `NonOwnerReads.visible_raw` and
  `MessageDisplay#messages_for_display(parts: true, markdown: false)` on a bare holder) and the automatic ids
  (`ParticipantTurns.automatic_ids`: a prompt whose saved `client_id` is no person's, the Engine's own rule for a
  record's `automatic`, so a turn's own messages tell it after a poison or a failed seed too; the analytics'
  records; the live ones; a delegate child's first turn), then `ParticipantView.messages` (the replies' content
  unredacted, for the text guard). spec/participant_turns_spec.rb checks it gives what chi web's whole-conversation
  read gives, turn by turn.
- **Projector** (the bundle's `Projector`): the filtered input as the fold reads it: symbol keys, a symbol type, no
  owner `event_seq`. Core's text guard, never-list and gate come after it.
- **Fold** (the bundle's `Fold`): `items` are the finished turns only, each settled from its own messages (a merged
  line of any person and a hard-cut line come back whole). `state` is `{status, waiting, current_turn, replay,
  queued}`: the running turn's start fields (`blind: true` when joined after a start the ring no longer held), its events since its start
  (≤ 2000, else blind), and the viewer's own queued entries. A snapshot and a stream's join read both, so a page never
  draws the running turn twice.
- **Seed** (`ParticipantInput.seed`, the filter's; the registration's `seed` passes it on): through `ParticipantView` (`current_turn` without its text, tools or
  generation; `queued_entry`; the waiting kind), plus the viewer's queued and running enqueued ids (a later
  `turn_dequeued` of theirs keeps its id) and the running turn's id when automatic.
- **Drawings** (`ParticipantInput#turn_drawing`, `ParticipantDrawings`; the projector passes them on): each finished turn's drawing
  as chi web drew it from the session's files before, read by the instance's `ParticipantDrawings::Reader`. The
  backfill reads `turn_drawings.jsonl` whole once (not cached) and covers every turn (`.cover` over
  `ParticipantTurns.visible` of the messages, no timing records, no cards: a turn with no line is made from its
  messages); each settle after it reads only the bytes appended since the last read (its turn's line; a torn last
  line is read again next time, a file that shrank from the start) plus the last few lines read before (a turn that
  ended between the attach and the backfill's read), and covers only its turn (`TurnDrawings.cover_range`, its
  messages made visible), so a settle costs its turn, not the session. The lines within the turn's range are each
  unfolded (`TurnAccumulator.replay_events`, no cards) through `ParticipantView.event` (the key guard after, core's text guard), its
  start's prompt the turn's own items', its end `.drawing_end`, by the line's turn id. The line of a turn that just
  ended is on disk before the audience sees its end (`TurnDrawings#append` is the accumulator's hook, subscribed at the
  Bridge's start, before any feed). Cost on the longest drawing file at hand (151 lines, 720 KB, 838 messages; M5
  Ultra): a backfill's 151 drawings about 50 ms in all (read, cover, projected and gated), 120 KB of drawings in the
  view (a drawing loses its tool output: 64 KB at most of the three sessions measured).
- **`turn_settled`** fires only when the settled items differ from what streamed as a page draws them
  (`Fold#same?`): on the recorded session (spec/support/participant_stream_session.rb) 2 of 13 turns, the
  merged-line turn and the hard-cut turn. A settle costs about 0.25 ms per turn there.
- **The view on disk** (`persist`: `AudienceViewStore.write`, core and generic: `<session dir>/view/<audience>-<viewer>/`,
  the audience's name and viewer key each checked to one safe path segment): the fold's `items` and `drawings` written whole to
  `<session dir>/view/participant-<grant id>/view.json` (`{v: 1, written_at, items, drawings}`, `AtomicFile`, 0600, its
  folder 0700) after the attach's backfill and after each settle, so it is the viewer's finished turns as of their
  last attached worker: a rollback leaves it at the next settle or attach, as it leaves the live snapshot. Only an
  attached viewer's is written (an active grant nobody reads writes nothing, a session nobody was invited to has no
  `view/`), and nothing refreshes it at a worker's start: the view is as of their last visit. It goes with the
  session (`SessionStores`, removal `:session_files`), stays through an archive (whose grants end, so nobody reads it)
  and isn't carried by a continue; a write after the session's folder is gone (a delete during a write in flight)
  writes nothing and makes no folder. Cost, drawings included: about 0.2 ms per write for the recorded session
  (11 KB), 0.5 ms for a synthetic 500-turn view (430 KB), plus about 3.3 ms for the copy of its items and drawings
  taken under the audience log's lock (M5 Ultra).

## chi web's side

chi web picks the audience from the principal's grant (`Web::Principal#audience`, `AudienceRef::BY_ROLE`), never
the page's query, and asks only a worker whose bridge.json lists it (`WorkerLink::Live#audiences`).

- **The stream** (`GET /api/sessions/:id/stream`, `Web::ParticipantReview#open_participant_stream`): the audience's
  stream as bytes (`BridgeClient.audience_path`, `#open_stream(path:)`, `StreamOpen.classify_audience`), only a
  `<seq>-<epoch>` cursor passed on. A worker without the audience is 503 `no_audience`; any other refusal 502 with no
  Bridge detail. The proxy re-checks the grant after each wait (`BridgeClient#read_stream`), so a revoke or the
  expiry ends the body within a poll.
- **The show** (`Web::ParticipantShow#participant_reads`): the audience's snapshot (its items and drawings) and the
  owner's `state`, never the owner's `/snapshot`, messages or drawing file: the session's json is loaded without its
  messages (docs/internals/participants.md, The main page's show). `?tail=1` answers from the same reads. Its `panels`
  (the bundles' participant_bar panels their role sees) come from the installed manifests, not the audience. Its `last_event_id` is the
  audience's cursor, which the page's stream opens from and reconnects from (`session_sync.js streamDropped`).
- **Without the audience's snapshot** (no worker, a worker that serves no participant audience, or a read that
  failed) the show reads the participant's view on disk (`AudienceViewStore.read`, by the principal's audience: its name and their grant's id) for the
  conversation and its drawings only, never the session file: no cursor, no running turn, `bridge_up` false, and one fixed line
  (`viewer.live_unavailable`; docs/internals/participants.md, The main page's show).
- **The page** re-reads the show at a `turn_settled` and at a no-cursor join's `snapshot` frame. It never pulls the
  turn sink, so `unknown_turn` never reaches it. A participant whose read had no live view re-reads on the hub's
  events at most once per 10 s, or when the session's status or bridge changes (`session_sync.js`).

A participant-side failure never reaches the owner: spec/web/participant_audience_stream_spec.rb has the fold raise
and checks the owner's stream and show stay whole while the participant gets a 5xx with no detail.

## Testing

`spec/bridge/audience_seam_spec.rb` runs the seam against a real Bridge over TCP with the toy audience
(`spec/support/toy_audience.rb`). The toy's projector keeps every event, its fold is the event list, and its
`turn_items` leaves redaction to core's stages. The seam spec covers attach and backfill, settle and the answer display,
replay and reset, poison and strike-out, refusals, revoke, `holds_worker` both ways, `#stop`, a slow client, pay
nothing, the owner's bytes, and core's stages around the toy (a key block and owner-only fields it passes on, an
input filter). The toy's stream passes the text guard too: its reply chunks come by whole lines, from a turn's start.
spec/bridge/audience_pipeline_spec.rb, audience_never_list_spec.rb and audience_gate_spec.rb run the stages alone
(spec/support/participant_chain.rb is the participant's, before the never-list and the gate). `spec/bridge/audience_feed_spec.rb` covers the feed, and
`spec/bridge/sse_writer_close_spec.rb` covers `SSEWriter#close!` and `project:`.

spec/participant_audience_spec.rb is the participant audience's gate, against a real Bridge: the red team's stream
fixtures through the stream, snapshot and turn sink; every shared turn-drawing scenario's view against the show's
conversation; a rollback and a turn that kept nothing; an automatic turn's prompt (seen live, joined mid-turn, after
a poison, with the seed failing); the recorded session from every audience cursor (no key text,
each turn once, which turns settle); a mid-turn join; the running turn and the viewer's queue; two viewers; a revoke;
pay nothing; the worker's registration; and failure isolation (the projector, display, settle, gate and seed each
raising: the owner's turn never waits, its stream's bytes are unchanged, the
Bridge keeps serving), on the bundle's declaration (spec/support/participants_bundle.rb: loaded from the source once
per process; `:participants_installed` installs it around an example). The bundle's spec/fold_spec.rb covers the fold,
and spec/participant_projector_spike_spec.rb compares it with chi web's show.
