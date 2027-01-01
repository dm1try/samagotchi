# Prompt caching: how a request is laid out, and how to keep it cache-friendly

A model server reuses work only for the **exact token prefix** it has already seen. Change one token and
everything after it is computed again (prefill). The local models we run (hybrid Qwen 3.6 / Ornith on llama.cpp
and Splash) can only resume from a **restore point near the end** of an earlier prompt, not from any shared
prefix. Anthropic (Claude via OpenRouter, or over the Messages API, `api: anthropic`) caches only up to an explicit
`cache_control` breakpoint. So the order of what chi sends decides what a new turn, or a new session, has to pay
for.

Measured with prompt-cache slice 1 (2026-10-04, fresh sessions, ~7.7k-token prompt):

| Server | Before | After |
|---|---|---|
| Ornith on llama.cpp | 0 tokens reused, 6.4 s prefill per session | 94% reused, 0.5 s |
| Splash Qwen 3.6 | 3.8 s | 97% reused from the 3rd session, 0.27 s |
| Sonnet via OpenRouter | full cache write, $0.024 per session | reads the stable part, $0.0035 |

## The layers of a request

From the first token to the last. Every layer is a prefix of the next request's layers, unless something in the
right-hand column happens.

```
 shared by every session ──────────────────────────────────────────────────  breaks it
┌──────────────────────────────────────────────────────────────────────────┐
│ tools        built-ins, then plugin tools sorted by (bundle, name),      │  a tool added/changed,
│              the tool index's find_tools/call_tool as bundle "index"     │
│              (per toolkit; MCP lines from load, the chi line per toolkit)│
│              those the session's toolkit declares (per toolkit)          │  /model, a profile change,
│              (chat: the `tools` field; native: the model's template)     │  a toolkit change
├──────────────────────────────────────────────────────────────────────────┤
│ SYSTEM, stable part                         SystemPrompt#system_prompt_with_index
│   [native thinking token] base prompt                                    │
│   not-loaded line (only when the toolkit leaves tools out:               │
│     not declared / removed)                                              │
│   rg guidance                                                            │  /thinking level,
│   system identity (+ model overlay)                                      │  /model, editing a
│   model notes (model_notes_* matching the model)                         │  memory / AGENTS.md
│   explicit (preloaded) memories                                          │
│   AGENTS.md (root → cwd)                                                 │  (picked up by a new
│   appended files (append_system_prompt:, --append-system-prompt)         │  process or a rebuild)
│   kit prompt (per toolkit: its kit's prompt: text, only when it has one) │
│   plugin prompt sections (chi.prompt_section, by (bundle, name))         │  chi.prompt_changed!
│   project + system memory indexes                                        │  a rebuild; a new process, but
│                ◄── remote Claude / Messages: cache_control breakpoint #1 │  not for memory lines alone
├──────────────────────────────────────────────────────────────────────────┤
│ SYSTEM, volatile tail (per session, least → most changing)               │
│   Participants: … (only while the session has participants)              │  first joins / last leaves
│   Model: this session runs on …                                          │  another session
│   working directory (location)                                           │  (expected: only
│   session id + log                                                       │  this tail differs)
│   [Gemma 4 native only: tool declarations after all of it]               │
└──────────────────────────────────────────────────────────────────────────┘
 shared by every turn of this session ─────────────────────────────────────
┌──────────────────────────────────────────────────────────────────────────┐
│ history      user / assistant / tool messages, APPEND-ONLY               │  !rollback, a failed or
│              (images: up to the newest N, cut in batches; ImagePlan)     │  cancelled turn's tail,
│                ◄── remote Claude / Messages: breakpoint #2 on the last   │  the image cut moving
│                    non-system message (Messages: its last user block)    │  a batch, history
├──────────────────────────────────────────────────────────────────────────┤  sanitizing (thinking
│ tail notes   reminders, turn notes, steers, the working-set note         │  stripped per spec)
│ new prompt   this turn's user message                                    │
└──────────────────────────────────────────────────────────────────────────┘
```

- The sections above are recorded as `prompt_parts` (`SystemPrompt#prompt_parts`, `PromptPart`: kind, label, chars,
  tokens at `TokenUsage::CHARS_PER_TOKEN`, ref, a memory part's scope; one per memory, file and plugin section, plus a
  `tools` part): sizes, and each part's place in the built prompt (`at`, `len`, `lead`, a 12-hex `digest` of its own
  text, the prompt's 16-hex `head` digest, `params` to fetch it again), worked out once with the build
  (`PromptLayout`) and saved on the session; the prompt's text is unchanged. Each builder returns its `Section` with
  its `Item`s (lead and text) where it renders them; the parts derive from the items, so their places can't drift
  from the bytes. `spec/prompt_parts_spec.rb` holds today's parts to a golden and every slice to its item. The text
  itself is not copied: the head is the session's `messages[0]`, which a part's place points into
  ([working-set.md](working-set.md#prompt-parts-as-sent)). `Engine#system_prompt` reads prompt, parts, notes and
  index from the one `Built` (`SystemPrompt#built_for`), and the turn-end warm-up builds with `record: false`.
- The system prompt is built **once per key** and kept (`SystemPrompt#build`, keyed by `[chat, thinking, layers]`:
  the loop, the thinking level, the turn's LLM context layers; a `/thinking` change builds under another key). All
  of them are dropped only on `@prompt_builder.reset!`, through `Engine#reset_prompt!(why)`, whose word the log's
  `prompt_changed` line names: a model switch (`Engine#switch_model!`: `model`), a served model's change
  (`#follow_served!`: `served`), a plugin's `tools_changed!` or `prompt_changed!` (`Engine#prompt_changed!`:
  `plugin`), a `/reload` (`reload`), a profile change (`profile`), a toolkit change (`Engine#apply_toolkit!`:
  `toolkit`), or the first participant joining and the last leaving (`participants`). A per-turn rebuild would break everything below it. `reset!` swaps in a new cache
  (no lock; it runs on plugin and Bridge threads, and inside a build through the profile lookup): a build it lands
  in returns the same bytes but is not kept, so the next build reads the sources again.
- **The memory list after a restart.** A new worker's first build would read the memory indexes again, and one line
  another session changed would cost the whole conversation's cache. So with `memory.index_on_restart: keep` (the
  default) `Engine::MemoryListPart#built_to_send` compares that build with the parts the session saved
  (`PromptPart.changes`). When only `indexes@` parts differ, and in them only memory lines (`MemoryIndex::Changes`),
  at most 20, it cuts the old lists out of `messages[0]` (`WorkingSetPart.sent_text`) and builds again with them
  (`SystemPrompt#keep_index`); the result must have the saved `head` digest, else the current lists are sent. The
  kept lists stay until a `reset!`, and the next worker compares again. What changed goes to the model as a context
  note from "memory list" in the history, before the turn's prompt: once per state (its id carries the state's
  digest), with all the changes since the kept lists, and one closing note when the prompt holds the current lists
  again. Nothing else that changed (tools, AGENTS.md, a preload…) is kept back.
- The tools layer is shared **per toolkit** (configuration.md, "Toolkits"): sessions on the same toolkit share it,
  and a chain's links keep theirs. A session's toolkit is saved when it is created and never resolved again from
  config. A change (`/toolkit`, `ctx.use_toolkit`) is applied only at a turn's start (`Engine#apply_toolkit!`,
  beside `apply_staged_tools!`, then `reset!`): the chat loop builds `tools:` per request from the turn's
  `Tools::ToolSurface` (built once in `Engine#generate` from the Registry, under the layers the turn's prompt was
  built with), so its requests declare what the turn's prompt does, and a mid-turn change shapes only the next
  turn's surface. The native declarations, the not-loaded line and the kit prompt come from a surface too: each
  `SystemPrompt` build reads the Registry once as `ToolSurface.for(registry, layers:)` (its `declared`, `left_out`
  and `index_only`, its toolkit's prompt), so the three agree and match the turn's (engine.md, "ToolSurface"). Under `full` nothing is filtered and no line is added: the bytes are what they were before
  toolkits.
- A strict closed kit (a `tools:` kit that does not list `call_tool`) never changes with new tools: its
  `left_out` tools all carry the `:outside` reason, which the prompt skips, and the not-loaded line and the
  tools part stay the same bytes (its prompt and declared tools are exactly its list, so a new built-in or
  plugin tool never reaches them). A lazy closed kit (one that lists `call_tool`) is the exception: its
  not-loaded line lists the undeclared tools, so it grows as new tools appear — as an open kit's does.
- A toolkit suggestion (`toolkit.suggest.mode: on`) is set before `apply_toolkit!` of the turn it was asked on
  (`TurnStages::ToolkitSuggestion#settle` → `ToolkitBinding#suggest`), and no request goes out before that, so on a
  session's first turn it costs nothing. Its **deferred switch** (a later prompt after `undecided`, within
  `toolkit.suggest.defer_turns` / `defer_tokens`) is engine-side, so `/toolkit`'s CacheConfirm doesn't apply: it
  changes the declared tools at the front of the request, and the server re-reads **system prompt + tools +
  conversation** on that turn. The defer bound keeps that conversation small; its notice says "from this turn".
- The candidate judge (`context.candidates.mode`, `ContextJudge`) adds nothing to the model's request: its asks
  go to System 1 only, and nothing it answers enters the running turn's history: on mode's attach writes only the
  session's context folder, and its note comes with the between-turn delivery (`ContextAbsorber`), never mid-turn.
  Its asks start beside the turn on any host. Bounded: at most two judged asks per candidate (one re-ask after
  `reask_after_turns` owner prompts), plus a deferred ask per owner prompt before a task is stated.
- System 1's asks (`SystemOne::Client`, `/v1/systemone`) go beside the turn on any host, the model's own Splash too,
  because they don't cost the session its cached prompt there. Measured 2026-11-01 on a local Splash with a 60k-token
  session: the next request still had 60,064 tokens cached in 0.13 s after 3 asks (0.09 s with none), and 60,160 cached
  in 0.18 s after 10 asks during generation; asks answered in 108-158 ms during a turn, and those 10 took the
  generation from 2.87 s to 4.43 s. An earlier guard skipped or deferred them on the assumption that an ask takes the
  slot and evicts the prefix, never measured there; don't rebuild it from that assumption. Not measured: a prefix past
  Splash's cache capacity (262144 tokens).
- A kit's prompt text (`toolkit.kits.<name>.prompt:`, `chi.toolkit … prompt:`) sits after the appended files and
  before the memory indexes (`SystemPrompt#kit_prompt_section`): one prefix per kit, never per-session text, so
  sessions on the kit share it; a memory write (the indexes after it) doesn't move it. It is part of the
  `Toolkit::Resolved` the Registry holds, so a switch that changes only the text is a toolkit change
  (`apply_toolkit!` → `reset!`). `full` and kits without one send the bytes they sent before.
- A plugin's prompt sections (`chi.prompt_section`, `Plugin::PromptSections`) sit after the kit prompt and before
  the memory indexes (`SystemPrompt#plugin_prompt_section`), sorted by (bundle, name), each
  `From <bundle> (<name>):\n<text>`; with none (every block nil) the bytes are what they were before. A block runs
  only inside a build, never per request, so its text changes the prompt only at a rebuild: `/model` (a block
  reading `ctx.model` re-resolves for free) or the plugin's `chi.prompt_changed!`, which its command calls only
  after asking (`ctx.cache_confirm`, rule 6); a running turn keeps the prompt it started with (`turn_messages` puts
  it in the turn's messages once). A block that raises, returns a non-String or text over 2000 characters keeps
  the section's last good text for the session: a skip on a transient error would break the cache twice (and on
  Claude 5.x cost the preserved thinking each time). Its first failure also marks the plugin's version failed and
  may write a note (plan K1b): a file absorbed between turns, appended at the conversation's end, so the request
  being built keeps its bytes.
- A `/reload NAME` of a plugin with sections (plan K1) is one more reason for a reset: before the switch it reads
  the new blocks and the running ones (`PromptSections.strict`, `#peek`, writing nothing) and compares the texts.
  Equal texts (a code-only edit) reset nothing: a reset is never free, since a rebuild reads AGENTS.md, the memory
  indexes and model notes again, and an edit to one of those since the last build would move the first changed
  byte before the section. A changed text asks first (rule 6, the same question as a changed tool, one for both),
  and after the switch `Engine#after_plugin_switch` resets the prompt once; the words say the prompt is "rebuilt",
  never "from this section on". The swap drops the bundle's last good texts, so a new block that fails later shows
  the text the reload read (its seed), never the old version's.
- find_tools' description is a function of the toolkit and the source groups **at load**: `ToolIndex#declare`
  snapshots source group names and description lines (name, summary, callable count). `ToolIndex#refresh!` (from
  `ToolkitBinding#apply!` at a toolkit change, and from `Engine#apply_staged_tools!` when a plugin's tool set
  changed) filters that snapshot by the toolkit and rebuilds the `chi` line from the built-ins and plugin tools it
  reaches; it never consults live group names. The same group filter drives searches and deferred MCP tools.
  Whether `find_tools`/`call_tool` are declared (`Registry#index_needed?`) reads the groups and the entries
  registered at load (`Registry::Index#loaded`), never later ones: a plugin tool `chi.replace_tools` adds doesn't
  bring them in, and a loaded plugin tool it later removes still counts, so `find_tools` stays declared, perhaps
  with an empty `chi` group. That is deliberate: the declared tools stay the same for the worker's life. An MCP server that finishes booting
  between load and the first turn changes search answers only, so two sessions on the same toolkit with the same
  MCP cache send the same bytes. Kits that omit `groups:` keep their previous request bytes; switching only
  groups changes the prompt key and asks `/toolkit` to confirm the cache cost once the session has history.
- A worker's `execute` and `task_create` descriptions carry the finish wake's sentence ("if you end your turn before
  it finishes, chi tells you when it does"; `Engine.new(task_finish_notes:)`, set once as the worker builds its
  Engine); a `--non-interactive` one-shot's, and a worker's under `session.task_wakes: off`, don't. A session that moves
  between the two, or whose worker restarts after `task_wakes` changed, misses the cache once.
- On remote Claude, `LLM::PromptCache.mark` sends the system message as two text parts. The stable part carries
  breakpoint #1, so a **new session** reads it from the cache. The last non-system message carries breakpoint
  #2, so the **next request in the session** reads everything up to it. Mid and tail system messages never take
  a breakpoint. The split point comes from `SystemPrompt#stable_length` via the message's `cache_split:`, which
  never goes on the wire. `PromptCache.mark` keys on the model id (`claude`) and runs only for a remote host's chat
  requests (`OpenAIChat#cache_breakpoints`).
- On a Messages host (`api: anthropic`), `AnthropicWire.translate` sets the same two breakpoints on the translated
  request: the first `system` block (the stable part, when `cache_split:` splits it) and the last user block that
  can carry one (never a thinking block, never one from a mid or tail system message). It doesn't look at the model
  id: every chat request carries them, unless the host's dialect has none (`Dialect#cache_breakpoints`: `fireworks`,
  an automatic prefix cache) or the host refused `cache_control` with a 400 (no breakpoints for that worker's life).
  [anthropic.md](anthropic.md) has the details.
- On a Messages host the tools a session reaches but doesn't declare go in `tools` deferred (`defer_loading`), after
  the declared ones, never marked. Their presence is a flat ~93 tokens of the cached prefix, whatever their number
  or names: a request with none and one with some don't share a prefix (measured 2026-10-22: a full + MCP session
  read nothing of the prefix main's chi had cached, then read its own), but the list may grow mid-session (an MCP
  server's `list_changed`, a tool sorted in mid-list) without a re-read. A find_tools hit's load goes in its own
  tool_result (`tool_reference` blocks) with the text beside it, rendered the same in every later request (a
  loaded name stays deferred, a stub once its source is gone), so the request after a load reads the whole prefix;
  the loaded definitions and the new result are the fresh part. A plugin's
  `ctx.load_tools` only appends (a system `tool_addition` after the user message, never a change to `tools`).
- A user's working-set drop (`/working-set drop`, [working-set.md](working-set.md#steering-drop-and-undrop)) changes
  an earlier entry: it is saved between turns, so the next turn's first request is the first to send the stub and
  the cache breaks there once, from the dropped output's entry on (the command's reply says that tail; an undrop
  after the drop was sent breaks it once more). It is sent under every strategy, so it is the one edit that rewrites
  history under `none`; without a drop, `none` sends the stored Array as it is. Its `working_set` note (what the user
  dropped or brought back) is a tail system message after the history, one per turn with ops, escaped as context
  notes are (`Prompt::ESCAPED_KINDS`). The turn-end warm-up never warms a drop sent after the turn: it misses once.
- **Participants** ([participants.md](participants.md#attribution)). A participant's message carries a wire-only
  header line (`Steer.review_header`), a pure function of the saved message (its `author_name` and its
  `participant_mode` stamp included: the pair header, or the review one for an older chi's message), so a replay sends the same bytes; the owner's
  messages are sent as before (`spec/review_contribution_spec.rb`, per loop and on a Messages host). The
  participants line opens the system prompt's volatile tail, after breakpoint #1: a new session's cache is
  untouched. It has one wording (`SystemPrompt::PARTICIPANTS_LINE`). The Engine checks the sidecar at each turn's start and rebuilds (`reset!`) only when the
  first participant joins and when the last leaves or expires: one history re-read each, then stable. Under D3(a)
  the declared tools stay the session's, so an author switch costs nothing: the participant boundary is a gate
  on the calls, not a toolkit switch. The forged-header mark (`(quoted) `) is a pure function of the text too.
- **A reply line** (an ask's `reply_for`, [thin-clients.md](../thin-clients.md#replies-that-fit-the-surface)).
  The turn's opening user message is saved with the surface's values (`reply_for`) and the line baked from them
  when the message is made (`reply_line`, `ReplyFor#line`); `content` stays the user's text. On the wire the
  opener is: its header (a visitor's), then the `reply_line`, then the text (`Steer.wire_text`; a forged copy of
  the line's lead, `Steer::REPLY_LEAD`, in the text is quoted). The wire reads `reply_line` only, never the values,
  so a later release that rewords a value never changes an old turn's bytes. The first undeclared opener after a
  declared one gets the baked return line (`ReplyFor::RETURN_LINE`), found from the history alone
  (`ReplyFor.opener_fields`: the latest user message with a `turn_id`, no kind and not a `!` line; a step-limit
  Stop's reason has none), and none after it.
  All three copies of that message carry both fields: `ChatLoop#plain` lists them, `ChatLoop#wire_messages` calls
  `Steer.wire_text` for an opener with a header or a reply line, and the worker's checkpoint copy
  (`TurnCheckpoint#begin_turn`, what a kill before the first boundary leaves) gets the same `opener_fields`. About
  20 tokens per restricted message and per return; a session that never declares one sends its bytes as before
  (`spec/reply_for_history_spec.rb`: voice, web, voice, restart, voice, web on native, `openai` and `anthropic`).
- Side requests (idle recap, `/btw`) go through `IdleClient` with their own short system prompt (the recap's also
  asks for its auto title line, `RecapPrompt::TITLE`: static text, still that one request). On a current
  llama.cpp they don't evict the session (see the server settings below); chi never pins them to a slot.

## The turn-end warm-up

The next turn's prompt differs from the turn's last request at its tail: the previous answer's thinking is
stripped (the models' specs require it). A hybrid model on llama.cpp can only resume from a restore point, so the
next turn prefills from well before the end, more with every turn. `PromptWarmup` moves that work into the time
the user reads: after a completed turn, `TurnStages::Warmup#after` formats the next prompt up to where the new
user message starts (`KernelLoop#warmup_prompt`) and sends it in a thread (`Client#warm_up`: native
`/completion`, `n_predict: 1`, not streamed, no retries, log purpose `warmup`, then a `model warmup` line with
`cached=`, `prefilled=` and `prefill_ms=`).

- Only on a local llama.cpp host on the native loop, with `cache.warmup: auto` (the default). Never a remote or
  paid host, never the chat loop (Splash keeps its own cache; llama.cpp's chat path is not measured).
- Not after a failed, cancelled or step-limited turn, nor when a reminder is due, a steer is carried or input
  waits (the next turn starts at once), nor in a `--non-interactive` run.
- **Slot rule.** The warm-up runs on the slot the turn's last request used (`id_slot` from its stream). The next
  request is pinned to that slot only while the warm-up still runs, so it queues behind it; once the warm-up is
  done nothing is pinned. Pinning across an idle gap is the one thing that hurts: a pinned request to a slot the
  server has since cleared skips its prompt cache and prefills everything (measured 0.5 s → 12 s). For the same
  reason `id_slot` is a reserved sampling key.
- What breaks it (the warm-up simply misses): a system-prompt rebuild (`/thinking`, `/model`, a tool change),
  the image cut moving a batch, `!rollback`, a block fix that patched the last answer.

**A block fix patches the last answer before a turn sends it.** A block the page couldn't draw in the newest answer
is asked for again on the side, and when it comes back before the next turn starts the answer's text holds the fix
([block-renderers.md](block-renderers.md#a-failed-block-is-asked-for-again)): that is the one change to an earlier
message a turn's request sees. The cached prefix ends before the answer on a remote prefix cache and on Anthropic's
Messages API (nothing lost); on llama.cpp the slot re-evaluates from the patched block (a few hundred tokens), and a
warm-up already sent loses its gain for that turn (measured 0.73 s against 0.11 s on a hybrid model). A fix that comes
back after the next turn started lands in the answer's `display` only, never sent to a model.

## The image window

A request sends at most `image.max_per_request` images (20 by default); older ones become placeholder lines
(`[image a.png 1280×800 not sent: an older image (chi sends up to the newest 20)]`). If the window slid by one
image per new image, every new image would turn the oldest sent one into a placeholder and rewrite history from
there. So the cut is a pure function of the image count (`ImagePlan.dropped_count`): nothing is dropped up to
the limit, then the oldest in whole steps of half the limit (21–30 images drop 10, 31–40 drop 20). Between two
step boundaries the earlier messages stay byte-identical; at a boundary the history from the newly cut image on
is prefilled once. The native and the chat loop use the same plan.

## Remote caches: TTL and routing

- **TTL.** Anthropic keeps a breakpoint 5 minutes after its last read; a session the user comes back to later
  writes its prompt again. `cache.ttl: 1h` sends `cache_control: {type: "ephemeral", ttl: "1h"}` on both
  breakpoints (the log line shows `cache=1h`). Off by default: a 1h write costs 2× the input price, a 5m write
  1.25×, a read 0.1× either way, so 1h pays off only when pauses of 5–60 minutes are common. The peer mail's cold hold
  reads the same TTL (`PromptCache.ttl_seconds`, `Engine#remote_cache_ttl`: [peers.md](peers.md), The worker's mail path).
- **Routing.** Every chat request carries a `Session-Id` header, which OpenRouter uses to keep a conversation on
  one provider. `cache.key: session` also sends the session id as `prompt_cache_key` in the body, the field
  OpenAI's API routes and caches by (OpenRouter honours it too); the log line shows `cache_by=session`. Only
  `api.openai.com` and OpenRouter get it, and only the session's own chat requests (not recap or `/btw`): a local
  llama.cpp, Splash or another gateway may reject an unknown field. Off by default. A Messages host never gets
  `prompt_cache_key` (`AnthropicMessages::DROPPED_OPTIONS`); its dialect may add a header of its own beside
  `Session-Id` (`Dialect#session_header`: `x-session-affinity` under `dialect: fireworks`, which keeps a session on
  the replica that has its cache).

## Reading the numbers

- The debug log's `generation_completed` line: `prompt=` (the request's prompt tokens), `cached=` (read from the
  server's cache), `cache_write=` (written to it, where the provider reports writes) and `reprefill=` (of the last
  request's prompt on the same model through the same host, what was prefilled again; a `/model` to the same bare
  model on another host is the switch's prefill, not a re-prefill). The baseline is the Engine's `ReprefillMeter`
  (`reprefill_meter.rb`), one for both loops: the last request whichever loop sent it, keyed by the model and the
  host's client (`ToolHost#client`, `ChatLoop#client`), so a switch to another host and back starts over on the
  way back; the turn-end warm-up resets it (`KernelLoop#warmed_up!`). The `http` line of a
  remote Claude or Messages request shows `cache=on` (or `cache=1h`) when it carried breakpoints.
- **"Why was the cache lost?"** Two `info` lines of the debug log, tag `model`, written only when something
  happened (`ReprefillMeter`; `RequestPrefix` keeps the last answered request as hashes and sizes):
  - `prompt_changed`, before a request goes out that doesn't just add to the last answered one, so it is there
    during a long prefill.
  - `cache_miss`, after an answer that read under half of the last prompt from the cache (of this one, when it is
    smaller or there is no last one), from 8,000 tokens on.

  ```
  prompt_changed iteration=1 at=tools changed=tools,indexes@project why=layers kept_est=0 prev=344844
  cache_miss iteration=1 by=chi at=tools changed=tools,indexes@project why=layers prompt=346507 cached=0 prev=344844 kept_est=0 idle_s=11160
  ```

  | Field | Says |
  |---|---|
  | `by` | `chi`: what chi changed is enough for the miss. `server`: chi kept at least half of the last prompt. `unknown`: a new worker's first request with the same system prompt and tools (the history can't be compared) |
  | `at` | The first that differs: `model` (the model, its host or the loop), `tools`, `system`, `thinking` (the request's thinking fields), `control_tokens` (they go out in the other form now, `LLM::LlamaServer`: the host gave another answer; no `kept_est`), `history`. On the native loop the tools are in the system prompt |
  | `changed` | For `tools` and `system`: the prompt parts that differ, by kind and scope (`indexes@project`), a plugin section as `bundle/name`. Never a memory's name or a path |
  | `why` | The reset's word (above), `layers` (the LLM context layers), `thinking` (the native level), `new_worker`, `new_version` (another chi version saved the session). For `history`, `old_thinking`: a new turn dropped the last one's thinking; `old_images`: the image window left out a message's images; without either, look for an `llm_context_apply` or `llm_context_edit` line beside it |
  | `kept_est`, `prev` | About how many tokens of the last prompt are still the same, and how many it had |
  | `idle_s` | The seconds since this worker's last answered request |

  A history change is logged from 4,096 lost tokens on. A change is logged once, however often its request is asked
  again. A host that never reports a cached count gets no `cache_miss`, but for the first request after a switch to
  it. A new worker's first request is compared with the parts its last one saved (`prompt_parts`), and names only
  the reasons its own start doesn't also give (`model`, `served`, `profile`, `reload`).

  What can mislead:
  - `by=server` means "chi kept enough", not "a server bug". A server that resumes only from a restore point can lose
    everything after a late change: `kept_est` is then under `prev`. A template can also drop old thinking itself,
    which chi can't see. A long `idle_s` points at an idle release or a provider's TTL.
  - `by=chi` after `/model` and back: the pause may be the real reason. Only the last request is known, not each
    model's.
  - `by=chi` for a new worker: the server may have dropped the cache in the pause as well. chi's change alone was
    enough.
  - `kept_est` is a guess from bytes, not tokens.
  - chi's own cut (`llm_context_cut`, [llm-context-edits.md](llm-context-edits.md)) is one break, at the first output
    it shortened (its `entry=`). Its pointers hold no time, id or count, so later requests only append.
  - An `at=history` with no `why` and no `llm_context_*` line beside it can be the image window leaving out a tool
    result's images (they go in a message of their own, after the result that changes first).
  - The native loop's prompt is one text: dropped thinking or images are `at=history` with no `why`.
  - A Messages host's adapter may ask again by itself after a 400 with another form of the request
    (`AnthropicMessages#chat`: tools, thinking, `cache_control`). That is not seen here, so a miss from it says
    `by=server`; the fix logs its own line.
- **Was the memory list kept?** One `info` line, tag `model`, at a new worker's first request, only when a memory
  list changed since the last one: `index_restart kept=yes why=only_list new=1 edited=2 removed=0`. With `kept=no`,
  `why` is the first of these that holds: `other_change` (another part of the prompt changed too), `no_head` (the
  old lists can't be cut out of the saved prompt; no counts then), `lines` (a line that names no memory changed),
  `cap` (more than 20 memories), `setting` (`memory.index_on_restart: fresh`: `keep` would have kept them), `digest`
  (the prompt with the old lists was not the sent one). With `kept=yes` there is no `prompt_changed`, and a miss
  says `by=unknown`.
- The warm-up logs `model warmup` with `cached=`, `prefilled=` and `prefill_ms=`.
- `/stats`: "cached N (P%)", "cache writes" and "re-prefilled" for the session, and this worker's last `cache_miss`
  in words (`last cache miss:`, from `ReprefillMeter#last_miss`; not saved).
- A healthy session: from the second request on `cached=` is close to `prompt=`; a second fresh session in the
  same project reads everything up to the volatile tail.

## Rules for changes

1. **Stable first, volatile last.** Anything that differs between sessions or turns (ids, paths, times, the
   model line, counters) goes at the very end of the system prompt, ordered by how often it changes. Never put
   a per-session value in the stable part. A guard spec checks that model, location and session are the last
   sections (`spec/system_prompt_model_spec.rb`).
2. **History is append-only.** Never rewrite an earlier message. Add a note at the tail instead. If a model's
   spec forces a rewrite (e.g. stripping previous-turn thinking), accept the re-prefill and note it. Within a
   turn both loops keep the turn's replies as sent across a mid-turn steer, a plugin's nudge and a Continue's text
   (`ReasoningHistory.run_start` fixes where the run's reasoning starts), so the request after a steer is the one
   before plus the steer; a new turn drops the previous turn's reasoning under `turn` (one re-prefill from its
   first reply, on a server that renders it; a stock Qwen template without `preserve_thinking` re-renders from the
   reply before every user message whatever chi sends). A worker's
   mid-turn checkpoint (`TurnCheckpoint`) is append-only too (the history plus what the loop appended) and
   never changes the request bytes. On Messages with Claude 5.x a change to the prefix (the system prompt, the
   tools, an earlier message) also costs the thinking blocks after it: one 400, then chi drops them for good
   (internals/anthropic.md, "Preserved thinking").
3. **Deterministic order.** Tools, memory lists and anything else that's rendered from a hash or a set needs a
   fixed sort. Plugin tools are sorted by (bundle, name) whatever order their plugins finished starting in
   (R5a).
4. **Don't rebuild the system prompt per turn.** Rebuild only when its content really changed (`reset!`). A
   plugin's prompt section is the same text for the same inputs, and its `chi.prompt_changed!` is called only when
   its text changed.
5. **Measure.** Every generation logs `prompt=`, `cached=` and, where the provider reports it, `cache_write=`
   on its `generation_completed` log line. `/stats` shows "cached N (P%)" and "cache writes". A change that
   drops `cached=` on the second fresh session is a regression. Update the prompt snapshot fixtures with
   `UPDATE_PROMPTS=1` and read the diff: a cache-friendly change moves sections, it doesn't reorder per run.
6. **Ask before a setting change that restarts the cache.** A session setting whose change makes the server read
   the conversation again asks a person at a web tab or a TUI first (`CacheConfirm`: the reply carries the
   `--yes` line, `SessionCommands::Result#confirm` and the `command_ran` event's `confirm`). Each setting has a
   classifier: `Thinking.cache_cost` (`:full` for Gemma, `:provider` for a remote chat host, `:tail` otherwise) and
   `ReasoningHistory.cache_cost` (`:history` for a change to or from `all` once an earlier reply has thinking),
   `/model` (`SessionCommands#model_ask`: `:full` for any other resolved ref, `Engine#model_switch_ref` checking
   the name first, so a typo errors instead of asking; every switching branch, `--default`, `--alias`, `clear`), and `LLMContextCommand#cache_cost` (`:full` for forget
   on or off, `:history` for a layer with applied stubs turned off; stale on, the apply rule and the budget only
   decide when a batch's break comes, so they don't ask).
   `CacheConfirm.needed?` asks only for `:full`, `:provider` and `:history`, when the effective level changes and
   the session has a model reply. The confirmation estimates the reread size from the latest known context count:
   the whole conversation for `:full` / `:provider`, or up to the first changed reply for `:history`; it omits the
   estimate when no count is known. On `api: anthropic`, a `:full` / `:provider` change also warns that preserved
   thinking in replies is dropped from then on. The words say when the cost lands: the change costs nothing, the next
   turn pays ("The next turn starts without a prompt cache: X reads the whole conversation again (about N tokens).
   Nothing has changed yet.") — the parenthesis also names how many of those tokens the last request read from the
   cache (`176k of them cached now`, left out when the provider reported none) and, when the model that will read the
   conversation again has a configured price, the cost of reading those tokens uncached at its input rate (`≈$0.27`,
   left out without one; for `/model` the new model's price). The agent's plugin_reload card repeats the parenthesis
   in its own sentence (`If its tools or prompt text change, the next turn reads the whole conversation again (…)`),
   before its rights sentence, when the session has a model reply. `CacheConfirm` owns every sentence
   (`Confirm#title`, `#body`, `#button` per kind,
   for the web's warning block; `#text` with the line to send, for the TUI). A new setting with a cost adds its
   classifier and goes through the same step. A launch flag (`chi --model`, `--llm-context`, `--thinking` on an
   attached or resumed session, `LLMContextOverride.command_line`) and the session bar's ⚙ panel, whose note states
   the cost in the same words (`cache_cost_text.js`, read by `settings_chip.js`), send their line with `--yes`:
   typing the flag, or the Set, is the choice. The info bar's model picker (`model_switch.js`) sends no `--yes`: a
   pick is not the choice to pay, so it asks as a typed `/model` does. A plugin command asks
   through `ctx.cache_confirm(line, changed:)` (cost `:full`: its prompt section is in the stable part), with the
   sender's flag `SessionCommands#run` gives it (`CacheConfirm.asking`), and returns `[text, confirm]`.
   A `served` model (`main:served`) whose host now serves another model restarts the prompt as a `/model` does
   (`Engine#follow_served!` at the turn's start: the system prompt rebuilt), without asking: nobody chose it, and
   the server's KV cache is the old model's anyway. Its per-turn check is one `GET /v1/models` before the prompt is
   built; an unchanged answer changes no byte.
7. **No wall-clock time rendered at wire time.** A history entry's `at` (`MessageTime::KEY`, when it happened) is
   display-only: no wire format reads it, and a guard spec checks that `ChatLoop#wire_messages` and
   `Prompt.format_with_images` give the same bytes with and without it (`spec/message_time_history_spec.rb`). A
   time the model should read is baked into the message's content when the message is made (a context note's
   frame, the reminders' header), so a replay sends the same bytes whatever the time zone or DST.
8. **Control tokens' stand-ins are a function of the text and its role alone** (`LLM::ControlTokens`, engine.md): the same history
   gives the same bytes, an answer saved as real text goes back as the stand-in the server has cached, and a request
   without such words, to a remote host or under `control_tokens: keep` is byte for byte what it would be without them.
   A llama.cpp session that already held such words before chi did this is read again once, from the first one, when its
   worker restarts on the newer chi.

## Server-side settings worth knowing

- **Splash:** `--persistent-cache` (with `--max-cache-disk`) keeps restore points across restarts. Splash learns
  a new branch point on the 2nd session, so the 3rd one gets the full reuse. System 1's asks on the same server leave
  a session's cached prefix alone (measured 2026-11-01, above).
- **llama.cpp:** `--cache-ram` (the host-memory prompt cache, 8 GiB by default in recent builds) is what keeps
  sessions apart: when a task starts on a slot, the idle slots' state goes to that cache, and an unpinned request
  restores the best match on whatever slot it gets. So a recap or another session between two turns costs
  nothing (measured on Ornith: the next turn still reuses 11.9k of 12.3k tokens). Raise it for many or long
  sessions (roughly 0.25–0.3 GB per 12k-token Ornith session). `--parallel` matters little; pinning a request to
  a slot (`id_slot`) is the hazard. With `--cache-ram 0` or an old single-slot build, a recap does evict the
  session. `--ctx-checkpoints` controls how many restore points a hybrid model keeps. chi sends
  `cache_prompt: true` on every native request.
- **OpenRouter / Anthropic:** the default cache TTL is 5 minutes (`cache.ttl: 1h` for an hour, see above).
  Provider routing (which upstream serves a request) also decides whether a cache is there to hit.
