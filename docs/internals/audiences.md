# Audiences

An **audience** is someone other than the owner who gets their own projected, gated copy of a session from its
worker's Bridge, never the owner's stream. The Bridge serves it on its own routes, from its own log (its own seqs,
epoch, ring and fold). Code: `lib/samagotchi/bridge/audiences.rb` (the registry and the contract),
`bridge/audience.rb` (one attached instance), `bridge/audience_feed.rb`, `bridge/audience_gate.rb`,
`bridge/audience_routes.rb` (the routes, mixed into `Bridge`). The owner's stream, routes and bytes don't change
(spec/bridge/audience_seam_spec.rb checks that the bytes are identical).

Status: the seam is built. **No production audience is registered yet.** The participant audience is the first one
(P1.2), and chi web does not read audiences yet (P2). With nothing registered a Bridge pays nothing: no subscriber on
the owner's log, no thread, no `audiences` key in bridge.json.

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
| `viewers` | `-> { [viewer keys] }`: the viewers the idle tick attaches. |
| `active` | `->(viewer) { true/false }`. Cheap: asked on the tick, at every ask, and about once a `poll_interval` by the instance's thread. |
| `viewer_valid` | `->(viewer) { true/false }`: whether a route's `viewer` has a valid shape. |
| `projector` | `->(viewer) { obj }`, where `obj#event(event) -> [events]` and `obj#turn_items(messages) -> [items]`. Built anew for each generation. |
| `fold` | `-> { obj }`, where `obj` has `#apply(event)`, `#items`, `#state` (a Hash), `#settle(turn_id, items)` and `#turn(turn_id)`. It is the only source for the snapshot and the turn sink. |
| `secrets` | `-> { [String] }`: the owner's literals the gate redacts (the worker injects them; a stub in specs). |
| `persist` | `false` (`:turns` is P3). |
| `holds_worker` | Whether its streams and requests count as the owner's do (below). |
| `sinks` | Some of `%i[stream snapshot turn]`. |

The registry is `Audiences#register` / `#fetch` / `#to_sidecar`. The Worker passes it in as
`Bridge.new(audiences:)`; the default is an empty registry. `Audiences.new(poll_interval:, feed_capacity:)` defaults
to 1 s and 1024.

## How events flow

```
owner event log ──notify (under its lock)──► the owner's observers and writers (unchanged)
        └─► AudienceFeed (one per instance: a type check and a push, on the turn's thread)
                 ▼  the instance's thread (pop with a timeout)
            ClientEvent.project → JSON round trip → projector#event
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
  same fold. That costs one `TurnRanges.of` over the messages per settle.
  - When the end says `display_pending`, the settle waits for the next `answer_display` (and uses its messages, which
    hold the display). If none comes, it runs at the next turn's start or end.
  - The streamed items stay, with one debug line, when the end names no kept range or when `turn_items` is empty,
    raises or doesn't fit.
- **Generation** (`Audience::Generation`: epoch, log, ring, fold, ready latch, writers). It is swapped under the
  instance's mutex. A writer is built from one generation and registered with it in the same hold, so it never mixes
  two.

## Lifecycle

- **Attach** (`Audiences#attach`, idempotent). The instance subscribes the feed and takes the messages in one hold of
  the owner's log, so no event falls between the two. Its thread **backfills** every finished turn
  (`TurnRanges.of`, `turn_items`, then the gate and `fold.settle`) before its first event, then opens `ready`. A turn
  running at attach streams blind and is settled at its end. Attaching happens in two places:
  - on the worker's idle tick (`Bridge#audiences_tick`, beside the participant gate's watch in `Worker#idle_pass`),
    for each registration's active `viewers`;
  - on any route ask while the viewer is `active` (mid-turn too). An ask waits up to `READY_SECONDS` (10 s) for the
    backfill.
- **Detach.** The feed is unsubscribed, the thread stops (joined for up to 1 s; a backfill stops at its next turn),
  the writers `close!` (the previous generation's too, mid-poison), the backfill latch opens (a waiting ask returns
  at once) and the generation is dropped. This happens:
  - on the tick when the viewer is no longer active;
  - at an ask for a viewer that is no longer active;
  - from the instance's own thread when `active?` turns false or the Bridge stops (a mid-turn revoke is noticed
    within about one `poll_interval`);
  - at `Bridge#stop`, which signals every instance first and then joins them.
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
- `GET …/snapshot?viewer=…` → `{items:, state:, event_seq:, event_id:}`, taken under the audience log's lock.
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

## Testing

`spec/bridge/audience_seam_spec.rb` runs the seam against a real Bridge over TCP with the toy audience
(`spec/support/toy_audience.rb`). The toy's projector keeps every event, its fold is the event list, and its
`turn_items` leaves redaction to the gate. The seam spec covers attach and backfill, settle and the answer display,
replay and reset, poison and strike-out, refusals, revoke, `holds_worker` both ways, `#stop`, a slow client, pay
nothing, and the owner's bytes. `spec/bridge/audience_feed_spec.rb` covers the feed, and
`spec/bridge/sse_writer_close_spec.rb` covers `SSEWriter#close!` and `project:`.
