# Background threads

chi runs many threads besides a turn's: a worker's Bridge accept loop and audiences, the context poller, the idle
scheduler, chi web's session hub and update check, task exit-status recorders, pipe readers, watchdogs.
`Samagotchi::BackgroundThread` (`lib/samagotchi/background_thread.rb`) is the one way to start those that can outlive
the method starting them, so a process can say which threads it has, of what kind, since when, and where each one is.
It **observes and never supervises**: it does no stops, no restarts and no rescue-and-continue. What a site does
around its thread (its rescues and log events, its stop flag, wake queue, join timeouts and kills) stays with the site.

## The rule

- A thread that can **outlive the method that starts it** (a loop, a one-shot whose caller returns first) starts with
  `BackgroundThread.start`.
- A thread that lives and dies **inside one method call** stays a plain `Thread.new` tagged `# thread-ok: why` on its
  line or the line above. These are a child's pipe readers (ended by its EOF or a kill, joined in the same method),
  per-call watchdogs and timers, and fan-outs the same method joins or kills. Four more kinds stay raw for their own
  reasons: a spawn inside a `Signal.trap` handler that lives for milliseconds (the TUI's WINCH redraw), the target of a
  `Thread#raise` (the TUI's `LineReader`), and the Bridge's per-connection threads (high churn, already tracked by the
  Bridge and counted by `open_streams`).
- Shipped bundles keep their raw threads: the helper is core-only, not exposed through `ctx` or as a plugin API.

**The `Samagotchi/RawThread` cop** (`rubocop/cop/samagotchi/raw_thread.rb`, in `rake lint`) flags `Thread.new`
(`Thread.start`, `Thread.fork`) in core `lib/` without the tag; `lib/samagotchi/bundles/` and specs are not covered.
Every core thread is either started with `start` or tagged, so `.rubocop.yml` excludes no core file from the cop:
a new raw thread is tagged or moved, never excluded.

## The API

```ruby
thread = BackgroundThread.start("session-hub", area: :web, kind: :loop) { run_loop }
BackgroundThread.start("audience:#{name}", area: :bridge, kind: :loop, priority: -3, report_on_exception: false) { run }
BackgroundThread.info(thread)                        # => Info(name:, kind:, area:, started_at:) or nil for a raw thread
BackgroundThread.list(name: "task_exit_status")      # the live marked threads, by exact name (all without name:)
BackgroundThread.join("task_exit_status", timeout: 5) # joins them, one shared deadline; returns the ones still alive
BackgroundThread.snapshot(frames: 3)                 # every thread of the process, grouped (below)
BackgroundThread.log_snapshot(:worker, "threads_at_hard_exit", frames: 3) # one JSON-payload log record
```

- **`start(name, area:, kind:, report_on_exception: nil, priority: nil) { … }`** returns the real `Thread`. Before it
  returns, the thread is marked (a thread variable holding its `Info`), named, and has the priority and
  `report_on_exception` given, whether or not its body has run yet: a caller or a spec that reads them right after
  `start` sees them. It raises `ArgumentError` for a `kind` not in `KINDS` (`:loop`, `:one_shot`) and for an `area`
  not in `LogLine::TAGS` (outside strict mode Log drops a record with an unknown tag, so every record the thread wrote
  would go missing). A `ThreadError` from `Thread.new` propagates as is. Inside, the thread sets its own name again
  (macOS names a native thread only from itself; Linux cuts native names to 15 bytes, the Ruby name stays whole).
- **How a thread ends, in the debug log:** a `:loop` whose block returns writes INFO `loop_ended` (`thread=<name>`);
  one whose block raises or calls `exit` writes ERROR `loop_died` (`Log.exception`, with the backtrace) and raises
  on, so `join` and `value` still see the error. A `SignalException` and a `Thread#kill` write nothing. A
  `:one_shot` writes nothing: its caller gets its error through `value`/`join`, and some use that as their return
  channel.
- **`list` and `join`** filter `Thread.list` by the mark. There is no registry: no lock (it works inside a
  `Signal.trap` handler and under a site's own mutex), nothing to prune, and a forked child sees only its own threads.
  `join` skips the calling thread and, as `Thread#join` does, raises a joined thread's exception.

**Names:** kebab-case "what", plus an optional `:<id>` (`session-hub`, `update-check`, `push-sender`,
`mcp-call`, `signal:<NAME>`). The names threads had before the helper stay byte-identical: `context-poller`,
`IdleScheduler::THREAD_NAME`, `audience:<name>`, `chi-sign-in`, `task_exit_status`.

**The loops started with `start`** (`kind: :loop`, so each ends in a `loop_ended` or `loop_died` record under its
area): in a worker `context-poller` (`context`), `idle_scheduler` (`idle`), `bridge-accept`, `audience:<name>`,
`relay-watch` (`bridge`), `scratch-watch` (`worker`) and a bundle's `chi-sign-in` (`plugins`); in chi web
`session-hub`, `update-check`, `auto-update` and `push-sender` (`web`); in the attached terminal `log-tail`
(`attached`) and `bridge-events` (`bridge`, a `BridgeClient#follow` stream). Each site keeps its own stop, join, kill,
priority and `report_on_exception`. The terminal's `activity-ticker` (`attached`) is a `:one_shot`: it lives as long as
one activity slot and ends each turn, so a loop record would be noise in `chi -v`.

## Unexpected pass failures

The context poller, idle scheduler, Bridge accept loop and chi web update check recover from an unexpected
`StandardError` in a pass. The first failure in a run keeps the loop's existing event and level; crash records keep
their backtrace, while the update check remains WARN without one. Further failures in that run are DEBUG records. The
first pass that completes successfully writes INFO `<event>_recovered` with `failures: N`. Each loop then uses its
stop-aware wait before another pass; the update check caps a failed pass's retry at the smaller of RETRY and its
configured check interval. The accept loop waits on its wake pipe, so `#stop` and `#close_intake` still end it
promptly. A failure in a wait itself still ends the loop through its outer rescue. This is separate from per-item
rescues such as `poll_failed` and `tick_failed`. The update check's own `check` rescue remains per-check: it logs its
WARN and retry state, and is not counted as an outer loop failure.

Not every loop retries: `BridgeClient`'s `EventStream` has no per-pass rescue, so an unexpected failure ends it as
`loop_died`. A `relay-watch` ends with its individual relayed question, and the bundle's `chi-sign-in` server is
short-lived; their failure does not strand a process-lifetime loop.

**The one-shots started with `start`** (`kind: :one_shot`: they write no records; a caller that joins or `value`s one
gets its error as before): in a worker `prompt-warmup`, `model-list:<host>` and `model-relist` (`model`),
`plugin-init:<task id>`, `anytime-command:<command's name>` (`/btw`; never its line) and
`private-command` (`plugins`), `idle-recap` (`recap`), `side-judgment:<kind>` and `side-aside` (`system_one`), `toolkit-warmup` (`toolkit`), `keychain-read` (`config`), `task_exit_status` (`turn`,
which `TaskRuntime.quiesce!` joins with `BackgroundThread.join`), and `delegate-wake`, `task-stop:<task id>` and
`signal:<NAME>` (`worker`; `WorkerSignals#fire` starts it inside a trap: `start` takes no lock and writes no log for a
one-shot); in chi web `session-sweep`, `schedule-tick`, `web-restart`, `open-browser`, `model-lists`,
`update-install` and `worker-restarts` (`web`); in `chi mcp serve` one `mcp-call` per tool call (`worker`; not named
after the client's id, which may be any JSON). Each site keeps its own joins, timeouts, kills, lists of threads and
`report_on_exception`.

## The snapshot

`snapshot(now:, frames: 3)` is for debugging and never on a hot path. It covers **all** of `Thread.list`, the raw
threads too (WEBrick's, a Bridge connection's, a pipe reader), and answers
`{ total:, groups: [{ group:, count:, kinds:, threads: [...] }] }`, the biggest group first, with no cap.

- **The group** (`group_key`) is a thread's name up to its first `:` (`audience:toy` goes under `audience`); for an
  unnamed thread its creation site, read from `Thread#inspect` as `path:line` (a Bridge connection thread from
  `Bridge::AcceptLoop#accept_loop` is `bridge/accept_loop.rb:<line>`: a path under `lib/samagotchi` relative to it,
  any other its basename); `main` for the main thread; `unknown` for a thread with neither (a `Process::Waiter`).
- **`kinds`** counts the group's `loop`, `one_shot` and `raw` threads.
- **Each thread** has `name`, `status`, `kind`, for a marked one `area` and `age_s`, and with `frames:` above 0 its
  top `frames` backtrace lines as `path:line`. `frames: 0` reads no backtraces.

**Cost**, measured with 200 sleeping threads 20 frames deep (Ruby 3.3.14 and 4.0.7 alike, Apple silicon): a median
0.4 ms (1.4 ms at worst) with `frames: 3`, 0.15 ms with `frames: 0`; the answer is about 27 KB of JSON with frames.

## Snapshot records

`log_snapshot(area, event, frames: 3, **fields)` writes one `Log.info` record whose payload is JSON, and returns the
same snapshot. Its stable shape is `total` and `groups`; each group has `group`, `count`, `kinds`, and `threads`.
Each thread row has `name`, `status`, and `kind`; marked rows also have `area` and `age_s`, and rows have `frames`
only when `frames` is greater than zero. Raw threads have no `area` or `age_s`. A 200-thread snapshot is about 27 KB,
below the log's 64 KiB payload limit. If a larger snapshot exceeds that limit, the record keeps the group counts and
only each group's first thread row (including its frames).

`Worker#signal_hard_exit` writes `threads_at_hard_exit` (`area: :worker`, `frames: 3`) on a short-lived thread and
joins it for at most 1.0 second before invoking the hard exit. This snapshot is best-effort: a blocked or raising
snapshot cannot hold up the safety exit.

A worker, chi web and the attached terminal write one `threads_left` record at exit when marked threads remain.
Its `names` and `kinds` fields contain matching bracketed lists; the current thread and `signal:*` one-shots are
omitted. This best-effort diagnostic does not delay teardown.

A stuck worker's current snapshot is available at `GET /session/:id/threads` (`frames: 3`), which also writes
`threads_read` (`area: :bridge`). The route requires the Bridge secret and, unlike ordinary reads, does not update
`last_client_activity_at` or delay idle exit. Older workers answer 404. Read it with the session ID and port and
secret from that session's `bridge.json`:

```sh
curl -H "X-Chi-Bridge: $(jq -r .secret bridge.json)" \
  "http://127.0.0.1:$(jq -r .port bridge.json)/session/SESSION_ID/threads"
```

Snapshot records are the source for log readers. If a threads page is wanted later, it should be a chi page over
these records; there is no chi web debug route.

## In specs

The suite reports, and never fails on, the threads an example leaves running: `spec_helper`'s outermost `around`
(`spec/support/thread_leftovers.rb`) takes `Thread.list` before the example and after it and its own `after` hooks,
and writes one line per example that left threads, keyed as the snapshot keys its groups, to
`tmp/thread_leftovers<TEST_ENV_NUMBER>.log` (one file per `parallel_rspec` process, cleared when the suite starts).
Ruby's and the gems' own lazy threads (Timeout's, WEBrick's) and `Process::Waiter` threads are left out. It never
joins, kills or waits: the common path is two `Thread.list` calls. `script/affected-specs --run` deletes the files
before its run and sums them into one `timing:` hint after it. A spec still stops and waits for what it starts
([testing.md](../testing.md#waiting-and-time), rule 3); the report shows where one doesn't.
