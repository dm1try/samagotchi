# The forget layer: forget_outputs

`llm_context.strategy` with `forget` (experimental; user docs: configuration.md, "LLM context: the forget layer")
lets the model forget its own tool outputs. A recipe for users: docs/configuration.md, "A recipe for long sessions
on frontier models" (both layers with a budget). The pieces:

- **The tool list is per turn.** `Tools::Registry` entries may name an LLM context layer (`layer: :forget`);
  `#entries/#names/#schemas(layers:)` and `#offered(name, layers:)` leave a gated tool out unless the turn runs under
  its layer. The turn's layers are `LLMContextStrategy::Resolved#active_layers` (`[]` under none): the native system
  prompt declares them (`SystemPrompt#build(layers:)`, `Engine#system_prompt` resolving the target's strategy), the
  chat loop sends them (`ChatLoop#tool_definitions`), the tool host dispatches and lists them (`ToolHost#dispatch`).
  Under none and `[stale]` the tool list, the system prompt and the wire requests are what they were. A model switch
  that changes the layers changes the tool list; it breaks the prompt cache anyway.
- **Ids** (`LLMContextView`, plan D2): with `:forget` among the view's layers every output with a stored id
  (`ToolIds`, `tool_ids` on the entry) is sent as `[name]` lead, then `[#tN] `, then its text; derived ids of legacy
  entries are never shown or forgettable.
- **The schema** is `ToolDeclarations.forget_outputs_schema(policy:)` (not in `TOOL_SCHEMAS`, which every turn
  declares; `BUILTIN_SCHEMAS` adds it for `BuiltinCalls`). Its description (about 520 tokens by chars/4, 820 with the
  parameters, since messages-edit P3) carries the spike's refined text, `llm_context.policy` (read when the Engine
  builds its registry), the note contract, the cost lesson and the words for steps, old answers and the list.
  Parameters: `ids`, `note`, `keep` (`"t42:12-40"`: forget t42 except those lines; a read's are file lines, kept
  with the edit's `keep_offset`, start_line - 1), `restore`, `steps`, `list`, `dry_run` (below), none required
  (a restore needs no note); `Tools::ForgetOutputs.parse` reads ids and ranges from lists, JSON strings or words.
- **The call** (`ToolHost#forget_outputs`, through the handler's kctx as ask_user_question does) runs
  `LLMContextForget.call` on the running turn (`ToolHost#llm_context_turn`, a `LLMContextForget::Turn` of the
  turn's conversation and ContextStatus that both loops set as a turn starts). It names only outputs that pair with
  their calls for sure (`LLMContextStale.paired_runs`: by tool_call_id, or a joined entry's runs by their calls'
  `[name]` leads); the view shows ids only on those. The conversation's last step is the forget's own (both loops
  add the model's entry before its calls run). Per id it refuses (with the reason in the result): an output of the
  `protect_steps` steps before that one; a read `LLMContextStale.protected_ids` names (a file edited or written in
  those steps, counted with the forget's own: `protect_steps + 1`) unless the forget keeps lines of it; a keep
  outside the output's lines, of a preview, or holding all of it; an output of `SMALL` (80) chars or less; an output
  with an edit already; an unknown id. What passes is saved as a staged `LLMContextEdit` of kind `:forget` (`by:
  "model"`, the note, `keep`), and the apply rule runs at once as at a request (`LLMContextApply.apply!`, through `ToolHost#apply_llm_context!`), so
  the result can say whether the batch goes with the next request or waits for the turn's end (never under
  `hard_edge`: a model forget applies at once there, taking the whole staged queue with it). `LLMContextApply`'s
  protect_steps hold covers stale's stubs only: a forget was checked when it was made.
- **The user's answers.** The result of an answered `ask_user_question` holds the user's words, so it stays like their
  messages: `LLMContextListing.user_answers` finds the outputs (through `call_tool` and in a native batch too; an
  entry whose runs can't be paired counts whole), and the output, or a step that holds one, is refused
  (`LLMContextBatch::Refused` `:user_answer`, `:step_answer`). The step's other outputs can go by their ids. A question
  nobody answered (dismissed, cancelled, an error) can go. A restore is not checked, and a plugin's edits and `/edits`
  have their own rules.
- **Restore** takes the forget off the entry (`LLMContextEdit.remove`, a new edits Hash); the next request sends the
  output again, outside the apply rule (the result says the tail the server reads again, and `ContextStatus#edited!`
  restarts the estimate). A read whose stub was sent isn't restored; a staged one is.
- **Which edits are sent** is one predicate, `LLMContextView#sends?(edit)`: applied, and its kind one of the view's
  layers or always sent (`LLMContextEdit::ALWAYS_SENT`: `:drop`, `:replace` and chi's own `:cut`; `ALWAYS_ON` is the
  first two, what is *hidden*: a side request reads a cut output whole). The view stubs by it and `WorkingSet` decides "still sent" by it. The view's layers are
  `LLMContextStrategy::LAYERS` (`stale`, `forget`), the strategy's words, not `LLMContextEdit::KINDS`: whatever a
  caller passes as the strategy, an edit kind no strategy names never becomes a layer that `LLMContextApply.apply!` would
  hand to `LLMContextApply.run!`. Both loops build their view with `LLMContextView.for(llm_context)` (the turn's
  strategy, none without one) and apply with `LLMContextApply.apply!(conversation, llm_context, moment:, context:,
  warmup:, emit:, model:, prompt_chars:, window:, image_tokens:, overflow:)` (the last four: the prompt about to be
  sent, for `hard_edge`, and the session's overflow flag; [context-telemetry.md](context-telemetry.md)), module functions that hold no loop state: the run, its `llm_context_apply` log line (with
  the run's model) and its ✂ row (`LLMContextNotice`; none for the warm-up's copy). `KernelLoop#llm_context_view` and
  `ToolHost#apply_llm_context!` are thin defaults over them (the native run's settings, and the pending
  `LLMContextOverflow` flag, which an apply only reads and both loops share), `ChatLoop`'s the same over its turn's.
  Their callers: `LLMContextPass` (before each request, and after one refused as too long), the turn's end, the
  warm-up and a `forget_outputs` call. Under none the view has no layers and, unless an entry holds a drop
  (`LLMContextEdit.drop_on?`, one scan), `#messages` returns the Array it was given.
- **The user's layer, always on**: an edit of kind `:drop` (`by: "user"`, the working set's drop:
  [working-set.md](working-set.md#steering-drop-and-undrop)) is sent under every strategy, none included, as
  `(dropped by the user) — read it again if the task needs it` after the output's lead. It is saved applied by the
  op itself, between turns, so the apply rule never holds it and no `[#id]` is added under none. One edit per id: a
  drop on an output that holds another edit keeps that edit's saved Hash in its `was:`, and an undrop puts it back.
  `LLMContextApply.measure`/`.weigh` and `#restored_line` build their views from the same class, so a drop counts in
  them under none too. The model can't take a drop off: forget_outputs refuses to forget or restore a dropped
  output, in `WorkingSetSteer::Refused`'s words ("dropped by the user").
- **Edits on any entry** (messages-edit P2, `~/.claude/plans/messages-edit.md` design 1–3): every edit is made by
  `LLMContextBatch.call` (the one place), which names what it acts on by refs (`LLMContextRefs`): `t41` a tool
  result, `step:t41` the step that made it (the model's entry with calls plus all its results), `#57:3fa2` any other
  entry (position counted as `ToolIds.refs_at` counts, plus 4 hex of a check of its role and text; the check strips
  both native profiles' thought blocks, so it is the same in the stored session and in the native turn's copy; a
  ref that no longer fits is refused, "the conversation changed: list again"), and a batch id for a restore. A whole
  entry's edit is saved under the key `LLMContextEdit::SELF`; a step as the usual edit on each result plus a SELF
  edit on its model entry, one batch (a forget's first step gets no SELF edit: it keeps its call). Kinds: `stale`,
  `forget`, `drop`, `replace` (with `text`); `drop` and `replace` are always on (`LLMContextEdit::ALWAYS_ON`) and
  never staged. A newer edit keeps the older in `was`. `by` may be `plugin:NAME`; the words live in
  `LLMContextEdit::WORDS` (a drop of an output that no plugin made keeps `DROP_STUB`; others read "(dropped by
  loop-guard: the note)", "(edited by redact: the note)" and the text). The view (`LLMContextView#messages`): a sent
  SELF edit on an entry without calls is one stub line in its role, and a model entry so stubbed loses
  `anthropic_content`, `thinking` and images (P1's H2). A step is left out only when its model entry's SELF edit
  and an edit on every run of its results are sent and none of its results loaded tools; else the call goes with
  its results as their edits say (the safe form; one result taken off while the call stays is never sent): a chat
  step's model entry then keeps its `tool_calls` but sends the stub for its text, without `anthropic_content` and
  `thinking` (R2-F2, owner option A). Not a native step (its calls are in its text) and not the last model entry sent
  (a run stopped between steps that a step-limit Continue goes on from: Messages wants that entry's thinking back,
  `last_calls`); those go as they are. A tool
  result's run the view can't cut out of its entry (a joined batch whose runs don't match its ids, an output holding
  `SEPARATOR` + "[x] ", or images with no `image_counts`) would be sent whole, so `LLMContextBatch` refuses an edit of
  it ("chi can't cut this output out of its batch, so it would still be sent; name its whole step instead",
  `Refused` `:uncut`; a forget's first step or a safe-form step whose results can't be cut, `:uncut_step`); the view
  and the batch share the check (`LLMContextView.stubbable?`). `/working-set drop` of such an output only is refused
  too (`WorkingSetSteer::Refused` `:uncut`). A left-out step's copies stay in the list, marked `LLMContextView::LEFT_OUT` (stubbed, no images, 0 in `chars`);
  `Prompt.sent` drops them before neighbours' roles are read (and `prefill_for` reads the same list),
  `ChatLoop#wire_messages` skips them after the pairs, the reasoning boundary and the image plan are worked out,
  `last_calls` over the sent entries (P1's H1). A dropped step's note is one more line on the nearest sent tool
  result before it in its turn ("(dropped by loop-guard: the note · 1 step after this result left out)", the owner's
  words of 2026-12-15); with none before it nothing is sent. A forget's first stub adds " · 2 more steps left out".
  The mark lives on the view's copies only. `LLMContextApply.saved_staged`, `.measure` (its tail starts at the first
  entry the batch changes: a note's result) and `LLMContextForget#staged` read whole-entry edits; the ✂ row
  (`LLMContextNotice`) groups drops and replaces per batch, lists steps, answers and messages by ref, names a
  non-model maker ("loop-guard dropped 2 steps") and carries `batches`; `LLMContextBatch.call(emit:)` gives an
  always-on batch made in a turn its row (a plugin's restore of a drop or a replace too, a `restore` group), and a
  plugin's batch on the stored messages gets the same row between turns (`Engine#announce_stored_edit`,
  [llm-context-edits.md](llm-context-edits.md)). Specs: `llm_context_formats_spec.rb` (P1's checks on the three formats),
  `llm_context_inturn_drop_spec.rb`, `llm_context_entries_spec.rb`, `llm_context_refs_spec.rb`.
- **Hidden or masked text and the side requests** (messages-edit P2b, design 13): what you or a plugin hid or masked
  (a `drop` or a `replace` in force) is in no later request to a model. `LLMContextView.side(conversation)`
  (`llm_context_side.rb`) is the one reader: the entries in their places, never fewer; each entry the view changes
  for an always-on edit is a copy whose content is what the model reads, marked `hidden`, with those edits taken off
  and nothing else of the original (`SIDE_DROPPED`: images, `anthropic_content`, `thinking`, `tool_calls`, `display`,
  `display_refs`); a dropped step's copies (its model entry too) are empty and also marked `left_out`
  (`side_text` leaves them out for a text reader). A step in the safe form keeps its call, as the request does (its text the stub the request sends).
  Forgets and stale stubs are not applied: what the agent forgot to save space can still be read. With no always-on
  edit it returns the same Array. The marks live on the copies only. The readers, each before any slice or copy:
  `Engine#plugin_messages` (`ctx.messages`: `/btw`, a fork, a peer's last answer, the late context judge),
  `Engine#hook_messages` (`before_turn`, `after_turn`) and both loops' `after_generation`,
  `Engine#messages_json_for_recap`, `ObjectivesRecord.record` (the objectives check and tracker),
  `ContextCandidates.owner_texts` (the context judge), `SessionChain#last_answer` (the continue note),
  `Plugin::Sessions#read` (the knowledge bundle's index), `Engine#fix_block` (409 `answer_not_sent` for a hidden
  answer), `Broadcast::ScopeCards.build` (its prompts; its `title` and `recent` lines copy a prompt field, `session.last_prompt` or
  `first_preview`, read through `LLMContextView.side_field`: as it is when nothing is hidden or it matches a message that
  is not, else that prompt as the model reads it); `Plugin::Sessions#read`'s `title` the same way and `TurnExcerpts` (a dropped step's turn does not pair), `FollowUps` (a page's follow-ups), `GuardBlocks` (a page's blocked calls: its counts read the stored messages, its texts are left out when a message of either step holds an always-on edit) and `SavedTurns` (a page's turns: the facts read the stored messages; a call's texts are left out when a message of its step holds an always-on edit, and a message or answer until that edit is applied, then it is as the model reads it). `Plugin::Sessions#fork` leaves the `left_out`
  copies out, takes the marks off and carries no drawing of a turn that held a marked copy
  (`TurnDrawings.carry(skip:)`). When a drop or replace lands on an entry the saved recap (or an attempt in flight)
  covers, `Engine#replace_session_messages` discards it (`IdleRecap#discard!`) and a new one is asked for once no
  turn runs (`IdleRecap#request_now`). Specs: `llm_context_side_spec.rb`, `llm_context_side_readers_spec.rb` (the
  promise, one marker per hidden entry through each reader; it covers the listed readers only: **a new reader of a
  session's text is a review point**), `llm_context_side_fork_spec.rb`, `llm_context_side_recap_spec.rb`.
  What it cannot cover: what was already sent; copies made before the edit (a reply file, a child forked or
  delegated earlier, the knowledge store's chunks until it indexes the session again, a peer's mail, logs); text read
  before it is an entry (`before_turn`'s `prompt:`, `after_turn`'s `answer:`, `after_tool_call`'s `output:`, the
  objectives audit of the prompt and the answer); a plugin's read in the turn the edit was made in (the running
  turn's copy shows its edits after it ends); your own page, the session file, a participant's page and
  `session.last_prompt`; an older chi (design 10: it knows neither `replace` nor `self`). A forked child's model
  entry that was hidden is plain model text there (no `edited` mark), so a replace's text is not escaped in the
  child's native prompt.
- **Steps, old answers, the list** (messages-edit P3): `forget_outputs` also takes `steps` (a step named by one of its
  outputs' ids, `"t52"` or `"step:t52"`), an old answer's ref in `ids` (`"#31:9c1e"`), `list` (`true`, or
  `"turn:7"` for one turn) and `dry_run`; `restore` also takes a step, an entry or a batch id. One call is one
  `LLMContextBatch` call: outputs, steps and answers in one forget op, so one first step keeps its call and carries the
  note (an output of a step the call names goes with its step). The checks (`LLMContextForget#plan`): an output by the
  rules above; a step by the protect_steps rule, its outputs' pins, the protect_steps rule's reads
  (`LLMContextBatch::Refused` `:step_read`) and no part edited already; an answer by `LLMContextBatch::Guard.refusal`
  (the model's own answers only, never the conversation's newest: "your last answer: it stays"; a message of the
  user's or a note: "not yours: …"). The small-output rule is an output's only. A restore of a step, an entry or a
  batch goes through only when every edit it covers is the model's own forget (`Guard.restore_refusal`: the user's
  drop answers in `WorkingSetSteer::Refused`'s words, case 19), and it is restored whole, a read in it too (a read
  named by its own id is still refused once sent). The output id a step's stub names (`[restore: t1]`) brings its whole
  batch back when the batch holds a SELF edit (steps or answers; design 7, `LLMContextForget#whole_batch`), named with
  what it held: "restored b3f9a (3 steps)". An answer's ref or a batch id in `steps` is refused ("not a step: …"). The
  answer for outputs alone is today's line; with steps or
  answers it is "forgot 3 steps and 1 output (b3f9a) · frees ~14k tokens", then "applied: the next request sends it;
  it reads 70k again" or "staged until the turn ends: now it would read 70k again"; a dry run says "dry run, nothing
  saved: would forget …" (and "would restore b3f9a (2 steps)" when it restores too). `list` answers
  `LLMContextListing`: a head line (tokens sent, steps, turns), the biggest turns, then at most 30 rows, the biggest first: `t41 · output · turn 4 · 12 steps ago · 8.2k tokens · tail 70k ·
  sent`; a step's row counts its call only (its outputs have rows), the newest answer, the user's answers and
  the call of a step that holds one are not listed, a row's state names
  an edit and its batch ("forgotten (b3f9a)", "dropped by the user (b1c2d)"). Never the texts. The tool's tail is
  computed in one pass over the view.
- **Your edits** (messages-edit P4a): `/edits` and the edits route, the user's own way to list, drop, replace and
  restore, and the list they share (`LLMContextBatch.list`), are in [llm-context-edits.md](llm-context-edits.md).
- **A big forget** never asks (a card nobody is there to answer would hold the turn), and is not weighed. It goes
  through in a delegate's session and a one-turn run too: it covers only the model's own work and can be restored. A
  participant's turn never gets here: `Guardrails::PairBoundary` denies the tool by its name and through `call_tool`, in
  every guardrails mode ([guardrails.md](../guardrails.md#the-agents-forget-never-asks)). The turn's wipe tally
  (`LLMContextForget::Turn#tally`) counts its plugins' edits, which do ask
  ([llm-context-edits.md](llm-context-edits.md)); a forget never writes to it, else a big one would make a plugin's small
  edit after it ask.
- **The user's pins**: an item the user pinned in the working set (`Session#working_set_pins`,
  [working-set.md](working-set.md#steering-pin-and-unpin)) is guarded against the model's forget only: forget_outputs
  refuses an output of it, in `WorkingSetSteer::Refused`'s words ("pinned by the user: it stays in your context").
  `ToolHost#forget_outputs` passes `LLMContextForget.call` a `pinned:` callable (`WorkingSet.pinned_ids` of the
  session's pins, by the projection's pairing, the Engine's `working_set_pins`), asked once per forget; a pin covers
  the item's later reads too. A restore of a pinned item's forget (one from before the pin) goes through. Stale stubs
  still apply (a superseded read's newer read is sent, so the pin holds in substance), and a pin changes nothing that
  is sent: no cache break.
- **Stubs** (`LLMContextView`): `(forgotten) <note>` on the first output of a call's forgets in a row, `(forgotten
  with tN: see its note)` on the rest (a run of the same note, author and stamp, no other output between them),
  ` [restore: tN]` on a non-read with a stored id, then each kept range under `lines A-B kept:`. The entry keeps its
  role, tool_call_id and images bookkeeping as for stale, and a find_tools result's `loaded:`, so a Messages host
  still gets the load's references (anthropic.md, "Deferred tools"); only the sibling text is the stub.
- **Offers**: `ContextStatus` (internals/context-telemetry.md). Its `TIDY`/`COMPACT` lines name no output, so a pin
  has nothing to take out of them; the refusal is how the model learns of one if it tries (and the turn-start
  `working_set` note says it was pinned).
- **Persistence**: the edits ride on the entries (plan D3), so `--resume`, rollbacks and forks keep the stubs and the
  restores; `/stats` counts each applied batch's re-prefill.
- **Measuring**: the bench's `forget_outputs` strategy (internals/llm-context-bench.md).
- **A peer's note text is history, not a tool output.** A peer agent's message comes with its text in its note
  (`PeerNote.block`, [peers.md](peers.md)), so the model needs no read for it. No layer stubs a note: neither
  `forget` nor `stale` acts on it, and it stays for the session's life. The caps bound it: a waking message holds up
  to the tool output cap, one that doesn't wake up to 2,000 characters (`PeerNote::HELD_CHARS`), and a longer one is
  a `<peer>_read` result (a plugin tool's output, forgettable as ever).
