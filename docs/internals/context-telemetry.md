# Context status telemetry

The kernel surfaces context-usage telemetry to UI consumers (status line,
web/SSE clients) as a `:context_status` stream event. The telemetry itself is
not injected into the model's conversation; what the model gets is one short
line, as a tail system message (`kind: context`), when usage rises into a bucket
whose guidance asks it to change how it works (from the second threshold, 40%
by default, up; never on a fall, and not again for a bucket a
resumed session's line already names):

`[CONTEXT: about 55% of the context window is in use (estimated; bucket=40plus). context moderate — prefer targeted and range reads over full-file dumps]`

Both loops do this, before each request (`ContextStatus`, one per turn). The
chat loop's estimate counts the conversation's text and tool calls, not the
tool schemas it sends, until the host's first count (its `usage`). So that a
turn's first request doesn't dip below the last turn's count (the schemas are
thousands of tokens), the loop keeps the last counted request
(`ContextStatus#last_count`, `{chars:, text_tokens:}`, on `KernelLoop` / `ChatLoop`),
and the next turn's estimate before its first count starts from it: that count
plus the chars the prompt has on top of it by `context.chars_per_token` (the rule
used inside a turn), or that count's share for a shorter prompt. The images
counted are those the request sends (`ImagePlan.sent_tokens`: none of a trimmed
output, none for a model that can't see them). The event carries a `status` string using this prefix:

`CONTEXT_STATUS ...`

Emission behavior:

- The estimate is emitted on every request (both loops, before each request),
  so the web and the attached TUI get a fresh number each time; the Engine also
  keeps the last one it saw (`@last_context_status`, from the stream handler),
  so a page or TUI that joins while a turn runs reads it from
  `session_state_snapshot` at once instead of waiting for the turn to end.
- The model's own `[CONTEXT: …]` line is still gated: it is left only on a rise
  into a guidance bucket (from the second threshold up), never on a fall, and
  not again for a bucket a resumed session's line already names.
- This is warn-only behavior (no automatic history truncation).
- When the model server reports real `usage` fields in the stream payload, the
  telemetry uses those actual token counts (prefixed `src=server`) instead of the
  synthetic char-based estimate (`src=estimate`). The guidance text is dynamic
  and escalates with the bucket: healthy → proceed normally; moderate → prefer
  targeted/range reads; elevated → be concise, avoid large re-reads; critical →
  write a short handoff note (state, next step) so the work can go on from it,
  and delegate broad work to subagents. Those last words are left out when the turn can't call `delegate`, neither
  declared nor through `call_tool` (`ToolSurface#callable?`), as in a delegate child on `child`. With custom
  `context.status_thresholds` the top bucket reads critical, the one below it
  elevated, the next moderate, and the first bucket (and the rest below) healthy.

After `/model` (`SessionCommands#switch_model`), the old model's percentage goes at once (`Engine#switch_model!`
clears the kept status), and `Engine#announce_switched_context!` sends a `:context_status` of its own, outside any
turn: the last turn's count (the old model's tokenizer's; the next generation replaces it) against the new model's
window (`EffectiveModel#context_window`, the lookup below: the running server first, one `/props` GET that a remote
chat host is spared; else the host's cached model list; else the configured window) and the session's budget,
with `context_window_tokens` / `context_window_source` (the web takes the window
from them) and `usage.source: "switch"`. It is kept for a client that joins later (`session_state_snapshot`'s
`context_status`). A window that doesn't resolve sends `usage: null` and `context_window_tokens: null`: the web shows
`ctx ?` and drops the old model's window (a chunk's usage then counts no %, until a `generation_started` brings a
window), and the attached TUI's status row drops its ctx until the next generation (the web's ctx tooltip then says
`Context window unknown until the next request` over the session's tokens, `ctxBarTip`, until that request starts;
plain `Context window unknown` after it, and for a session whose window lookup failed). Nothing is sent before the
session's first counted turn. A
hook's switch (`before_turn`) sends nothing: its turn's first request counts on the new model anyway.

The owner's show (`Web::SessionShow#shown_session_json`) passes the snapshot's
`context_status` to the page as `session.context_status`, which
`session_state.js#sessionStateFrom` reads as the ctx percent before any stream
event (it wins over the saved fill). With a window known and no percent yet,
`ctxBarTip` says `No context count yet: the next request counts it`; while the
session's turn runs (`window.running`, the info bar's own flag) the tooltip's
title is `Context in use (this turn so far)` rather than `Context used after
the last turn`.

A process that loads the session on another model than its last turn ran on (`Engine#session=`:
`SessionMetrics#last_model_ref` differs from `effective_model_ref`; a `--resume`'d one-shot with `--model`, a worker woken
after a `/model` with no turn since) drops the old window (`forget_model_reports!`) and calls
`announce_switched_context!(configured_only: true)`: the configured window only
(`EffectiveModel#configured_context_window`, no `/props` GET or model list, since a worker runs it before its Bridge
serves); without one, no percentage until the first generation reports the window.

Under an LLM context strategy (`ContextStatus.new(llm_context:)`, the turn's `LLMContextStrategy::Resolved`, given by
both loops):

- `llm_context.budget_tokens` (or a model's or host's `llm_context_budget_tokens`): the buckets count against the
  budget instead of the window, the smaller of the two. The event's `window_tokens` and the status line's percentage
  are of it too, and so are `payoff`'s top bucket and `hard_edge`'s budget edge (below). The share of the window
  itself is kept beside the display (`ContextStatus#window_pct`, the same measure over the whole window), for the
  apply rule only: it is in no event, snapshot or result. Without the forget layer the model's line names it, `[CONTEXT:
  about 62% of the context budget (64k tokens) is in use (…)]` (the window when that is the smaller), and its top
  bucket reads "context budget critical — avoid large outputs and re-reads, delegate broad work to subagents": no
  "summarize", as nothing in the model's hands shrinks the context.
- The apply rule knows two edges, at/over `LLMContextApply::HARD_EDGE_PCT` (95%): the window's (of the window itself,
  the server's own when it reports one) and the budget's (of what the buckets count against, the window's not
  reached). Without a budget under the window they are one. A budget is a soft limit a session can stay over, so at
  its edge a tiny trim must not go in on every request: each would cost a near-full re-read.
- In the top bucket with `llm_context.apply: payoff`, a stale-only batch applies only when it frees at least a
  tenth of the tail it makes the server read again (`LLMContextApply::TOP_BUCKET_MIN_FREED_RATIO`), at the budget's
  edge too; below that it is held (staged, grows, and turn end applies everything). A batch with a forget in it, the
  model's or the user's, is never held. At the window's edge (the stored `window_pct`) everything applies anyway. The
  `llm_context_apply` log line carries `entry=`, the first changed request entry,
  so a drop can be matched to the trim that caused it.
- With `llm_context.apply: hard_edge`, the apply runs before the request's `observe`, so it estimates the
  prompt about to be sent itself (`ContextStatus#estimated_pct_for` and `#estimated_window_pct_for`, the same math, no
  line left and no display updated; a `forget_outputs` call has no prompt and reads the stored values). At the
  window's edge everything applies at once; at the budget's, a batch with a forget in it or one that frees that same
  tenth of its tail; a model forget takes the whole staged queue with it anywhere, and nothing applies at turn end.
  Else a hold logs once, as payoff's does (`why: :held`; an apply logs `why: :hard_edge`). With `context.status` off
  there is no estimate, so `hard_edge` acts as `payoff` and warns once (`LLMContextApply.effective_rule`).
- After a request that didn't fit the window, each request applies everything staged, under every rule, until one
  succeeds (`LLMContextOverflow`, one flag, the kernel's, which `ChatLoop` shares: a chat turn's
  `forget_outputs` applies through the kernel, and a success on either loop clears it). A turn's error whose `context_overflow?` is true sets it
  (`#note!`), and so does a reply a full window cut, in both loops and whatever the reply holds (`#succeeded!`: finish
  `length` with `EmptyAnswerRetry.context_full?`, so not an output cap far from a full window, or
  `ChatResponse#window_exceeded`, Anthropic's `model_context_window_exceeded`). Any other reply clears it, a malformed
  or empty one too; an error, a Stop and a plugin's cut leave it, and a turn end and the warm-up neither read nor
  clear it. The row and the log say "after a context overflow" for a cut reply as well.
- chi's own cut ([llm-context-edits.md](llm-context-edits.md), "chi's own cut") asks `ContextStatus#prompt_size`: the
  same estimate, in tokens, and the real window. It answers with `context.status` off too (that hides a display), and
  gives no window for chi's default guess (`source: :default`) unless the server reported one with its counts.
- A request refused as too long doesn't fail the turn when something can go: the waiting trims all go in, chi cuts
  old outputs, and the same step is asked once
  more ([engine.md](engine.md#a-too-long-request)). Its `:context_status` is fresh, but the
  model gets no second line (`ContextStatus#observe`'s `line: false`), and counts the refused stream reported are
  dropped (`#server_usage=`). The log has `llm_context_apply … why=overflow` or `llm_context_cut … why=overflow`, then
  `generation_retrying … reason=context_overflow`; a retry that failed is followed by `turn_failed`.
- The forget layer replaces the guidance with tiered offers of `forget_outputs`, each line a readout,
  `[CONTEXT: ~52k/64k tokens in use (bucket=60plus). …]`: the readout alone in the guided buckets below the top two
  (CLM: how-to at low pressure makes a model wipe everything); "Finish the unit of work in flight, then tidy once
  with forget_outputs: …" in the one under the top; "Compact settled outputs now with forget_outputs: keep what
  you'll still edit against; don't wipe." in the top bucket, or over the budget (`observe`'s absolute check). They
  come at a turn's first request (`iteration_index` 0: the turn before answered, its outputs are settled) on a rise,
  again when the conversation's last line was the readout alone, and every turn while over the budget; mid-turn a
  rise offers only in the top tier, a lower one gets the readout alone (the layout check: pushed mid-task, models
  forget at the base rate). See internals/llm-context-forget.md.

Configuration:

- `SAMAGOTCHI_CONTEXT_STATUS` (`true` by default): set to `false` or `0` to disable telemetry.
- `SAMAGOTCHI_CONTEXT_WINDOW_TOKENS` / `context.window_tokens`: context window size for when neither the server nor the model's or host's config gives one (step 4 of the lookup below).
- `models.<key>.window_tokens` / `hosts.<name>.window_tokens` (config file only): the window for one model, or for every model on a host (step 3 below).
- `SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN` (default `4.0`): heuristic ratio for char-to-token estimation.
- `SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS` / `context.status_thresholds` (default `20,40,60,80`): comma-separated threshold percentages. They set the buckets, and the buckets' guidance gates the model's own `[CONTEXT: …]` line; the `:context_status` event streams on every request.

The `context.*` settings are read once, when the turn's `ContextStatus` is built, so a change counts from the next turn.

Per-chunk counts on the SSE stream: the Bridge sends each `generation_chunk` with chi's own `counts`
(`Bridge::ClientEvent`, from `ContextUsage.normalize` of the provider's payload) instead of the payload, and the
web's meter (`ctx.js#extractCtxPct`) counts their `total_tokens` against the window (their
`context_window_tokens` when the server reported one, else `generation_started`'s) or the budget when smaller, as
`ContextStatus` does. The rules:

- `ctx_pct` is not in `counts`: normalize computes it without the session's LLM context budget.
- Counts are cumulative for the request and appear only when the server reported any; a missing key means unknown,
  never 0. Fireworks' all-zero `message_start` gets no usage (`AnthropicAssembly#usage_payload`), and other zeros
  read as nil (`TokenUsage.first_positive`).
- `prompt_tokens` includes cached tokens: the Anthropic assembly adds the cache read and write in, and for llama.cpp
  `TokenUsage.from_payload` reads `tokens_evaluated` (the whole prompt) before `timings.prompt_n` (the uncached part),
  an order `spec/bridge/client_event_spec.rb` pins on a real fixture.
- `context_window_tokens` is there only when the payload reported a window (`n_ctx`, `context_window`); llama.cpp's
  `/completion` chunks don't.
- A remote host that reports usage only in its last chunk moves the meter at the generation's end, as before.

Context window lookup (`ContextWindow.resolve`, the first that answers wins; the event's `window_source` / the line's
`window_src` names it):

1. The running server (`Client#context_window`): llama.cpp's `/props`, the per-slot `n_ctx` (`:server`). A remote
   chat host has no `/props`, so the chat loop and the engine skip this step for it.
2. The host's model list (the chat adapter's `#context_window`, e.g. a provider's `context_length`; `:model_list`).
3. The config file's `models.<key>.window_tokens` (by the model's lookup names, as sampling and vision look a model
   up; `:model_setting`), else `hosts.<name>.window_tokens` (`:host_setting`). `ContextWindow.setting(lookup)` (the
   effective model's `ModelLookup`) reads it per turn for the effective model, after the hooks that may switch it.
4. `context.window_tokens`: `--context-window-tokens`, `SAMAGOTCHI_CONTEXT_WINDOW_TOKENS` or the config file (`:cli`,
   `:env` or `:config`).
5. `ContextWindow::DEFAULT_TOKENS`, 256000 (`:default`).

Settings (3 and 4) only fill in when the server and its list report nothing (a server that is down, a chat host whose list has no window). A
window the stream's `usage` reports itself (`n_ctx` / `context_window`) wins over all of these for that request
(`window_src=server`). `chi self` shows the offline answer (steps 3 to 5) and which setting gave it.
