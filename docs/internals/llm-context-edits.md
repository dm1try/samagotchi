# Your edits: `/edits` and the edits route

What a session's conversation sends to the model can be changed by three callers (the plan:
`~/.claude/plans/messages-edit.md`): the agent with `forget_outputs`, a plugin, and you. This page is about
**your** way in: the `/edits` session command and the HTTP route behind it (messages-edit P4a). The one operation
they all call, `LLMContextBatch`, its refs, the view and the side requests are in
[llm-context-forget.md](llm-context-forget.md) ("Edits on any entry", "Hidden or masked text and the side
requests", "Steps, old answers, the list"). The user-facing words are in [cli.md](../cli.md) (`/edits`).

## The list (`LLMContextBatch.list`)

`LLMContextBatch.list(conversation, strategy:, cwd:)` (`llm_context_batch_list.rb`, `LLMContextBatch::List`) is a
pure read: no Engine, no save. So `/edits`, the Bridge and chi web (with no worker, from the session file) build the
same list.

- **One edit** is one call's batch with something in force: saved, applied and sent under the strategy
  (`LLMContextView#sends?`). An edit saved before batches had ids is grouped by the view's key (kind, note, author,
  staged_at: `LLMContextNotice.key`); its id is then its first output's id, which `/edits restore` takes for the
  whole group. What an edit covers comes from `LLMContextNotice.groups` (steps, outputs, answers, messages), so the
  list and the turn's ✂ row name the same things. A batch's id ("b" and 4 hex) is one no edit of the conversation has,
  nor one kept under a newer edit (`was`): `LLMContextBatch.call` draws again while it is taken.
- **The turn** an edit is listed under: the last turn whose opening's time (`MessageTime`, local) is not after the
  edit's `staged_at` (UTC); both are read as Times. An edit made between turns sits under the turn before it. In a
  session whose openings carry no time, the turn that holds its first entry (`LLMContextListing.turn_numbers`).
- **The order number** is its place among the edits in force, by `applied_at`, then `staged_at`, then the batch id
  (the view's own order). chi's stale stubs are one count (`Stubs`), never numbered. A forget that waits for the
  turn's end (staged, the forget layer on) is in `waiting`, never numbered. An edit whose kind the strategy doesn't
  send (a forget with the forget setting off) is not listed.
- **Sizes** come from one pass over the view: an entry's own size less what the view sends of it, split evenly
  between the edits in force on it. A stub longer than its output counts 0. A restore's tail is what is sent from
  the edit's first entry on, plus what the edit frees. `sent` and `whole` are what the view sends of the whole
  conversation and its own size ("the model gets 96k of 275k").
- **Who**, in the list's own words: the model's edits are "the agent"; the others as the stubs name them
  (`LLMContextEdit.who`: "the user", a plugin by its name, "chi"). The stub bytes keep "the model".

The JSON (`List::Result#to_h`, `v: 1`): `strategy`, `count`, `freed_tokens`, `sent_tokens`, `whole_tokens`,
`turns` (newest first: `turn`, `at`, `count`, `freed_tokens`, `makers`, `edits`), `waiting`, `stubs` (`count`,
`freed_tokens`). Each edit: `id`, `by` (as saved), `who`, `kind`, `turn`, `order`, `note`, `what` ("3 steps,
1 output"), `items`, `freed_tokens`, `restore_tail_tokens`, `at`, `waiting`, and in the worker's answer, with the
session's model's price (`Engine#cache_restart_price`), `restore_cost` ("≈$0.39", `CacheConfirm.money`; none without a
price, at a 0 price, or in chi web's own read with no worker). Tokens are chars over `TokenUsage::CHARS_PER_TOKEN`.

## `/edits` (`EditsCommand`)

- `/edits` lists: a head line, the newest turn's edits (id, who, what, size, note), then one line per older turn,
  two to a line, at most `TURNS_SHOWN` (12) turns in all, then "… N older turns", chi's stubs as one line, the waiting
  ones as one line, and two lines of hints. `/edits turn N` lists one turn's edits. The list reads the
  conversation as the model has it now (`Engine#working_set_view`: the running turn's view mid-turn), so it runs
  mid-turn too, at once.
- `/edits restore ID…` takes an edit off whole (design 7): a batch id, or any ref of what it covers (`t41`,
  `step:t41`, `#57:3fa2`), widened to its batch, or to its group for an edit saved before batches. chi's stale stub
  is refused ("chi's stub of an outdated output: a newer copy is sent; nothing to restore").
- `/edits drop REF… [NOTE]`: the refs first, then the note (optional; the stubs carry it: a dropped output keeps
  `LLMContextEdit::DROP_STUB`, which names no note, as a `/working-set` drop does). A step drops whole
  (`step:t41`). Refused, with the ref: what holds a drop already ("already dropped", `WorkingSetSteer::Refused`), a
  ref that no longer fits, the system prompt (`LLMContextRefs::WORDS`), an output chi can't cut out of its batch
  (`LLMContextBatch::Refused` `:uncut`: it would still be sent; its whole step can go).
- `/edits apply JSON`: a request of the route (`{"ops": [{"op": "drop"|"replace"|"restore", "refs": […],
  "text":}], "note":}`, `EditsCommand.request`; a replace needs its text and a note). The route queues it so.
  However it comes (the route's change, a typed line), its JSON stays hidden: the catalog entry's
  `private_args: SessionCommandCatalog::EDITS_APPLY` is the check `/callback`'s address has, so events, echoes,
  previews and logs show `/edits …`, and sent as a message by a sender that may not send commands it is refused
  (`CommandIntake.private_args_refused`), never a prompt.
- A change runs between turns (its `mid_turn` is `:queue`: typed during a turn it waits for the turn's end, with
  the queued command's line), on a copy of the session's messages (`Engine#clone_messages`), through
  `EditsCommand.apply` (the user's rules above, then `LLMContextBatch.call` as `"user"`, weighed by
  `LLMContextApply.weigh`), put in place by `Engine#replace_messages` (a hidden entry the saved recap covers
  discards it) and saved. `replace_messages(messages, expected:)` is always a compare-and-swap under the event lock
  (`Engine#messages_read`, taken before the copy: `MessagesRead`, the session, its list and the list's size): when the
  session no longer holds that list at that size, or a turn runs (but the caller's own after its end), it raises
  `MessagesChanged` and nothing changes; the command answers its words ("the conversation changed while this ran:
  nothing was saved; run it again"), as `/working-set`'s ops do. The rollback window closes (`TurnFlow#note_conversation_changed`) and the working set is
  announced, as after a `/working-set` drop. `changed: [:messages]` makes the pages read the session again.
- It asks nothing first. Its answer names what it did, then the cost, in
  `LLMContextBatch::Guard.cost_sentence`'s words with "the next turn": "dropped 1 step and 1 answer (b3f9a)" /
  "Frees about 2.1k tokens. The next turn reads what comes after the first change again (about 48k tokens,
  ≈$0.24)."; a restore: "restored b3f9a: 3 steps and 1 output are sent again" and the second sentence alone
  (`cost_sentence(nil, …)`). The price is the model's (`Engine#cache_restart_price`).
- One structured record per change: `llm_context_edit` (`via: "edits"`, `by`, `batch`, `refs`, `what`,
  `freed_tokens`, `tail_tokens`, `sent: true`), and `llm_context_restore` for what it took back.

## Who may change (the sender check)

A change is yours only (design 6): a web tab, a chi TUI, a card's click, `chi send` from your own script. The
worker tells the command (`Worker::CommandQueuePart#yours?`: `ClientId.owner?`, and not `#as_parent?`;
`SessionCommands#run(yours:)`, false unless the worker says so, so a one-shot `chi -p "/edits drop …"
--non-interactive` is refused too). An agent's line (`agent:<name>`, which chi gives `chi send` from a chi
session's shell, Claude Code and Codex: `AgentCaller`) and chi answer's are refused with
`LLMContextBatch::Refused` `:agent_line`'s words: the agent's way in is `forget_outputs`. The list is anyone's.
Participants never reach `/edits`: chi web and the Bridge refuse their commands first (`CommandIntake.allowed?`).
Trust model: senders name themselves, as for `/reload`; this guards a trusted agent against an accident.

## A plugin's way in (`ctx.conversation`, messages-edit P5)

`Plugin::Conversation` (plugin/conversation.rb) is the plugin side: `entries`, `edit`, `restore`, as
`"plugin:NAME"`; it finds where the call lands through the host's `conversation` seat and runs `LLMContextPlugin`
(llm_context_plugin.rb) there. The user-facing contract is in [plugins.md](../plugins.md#editing-what-the-model-is-sent-ctxconversation).

- **Where** (`Engine::PluginConversationPart#plugin_conversation_place`, by `TurnState#phase`): on the turn's thread
  before its end (`:turn`), a hook edits the loop's own copy (`ToolHost#llm_context_turn`, matched by turn id:
  `before_turn` still sees the last turn's copy and is refused), with the turn's emit (the ✂ row) and wipe tally.
  After `end_turn` (`:post`: `after_turn`, `session_end`; `TurnState#ended!`) and between turns (`:between`, a
  command) it edits the stored messages: on a shallow copy with only the touched entries dup'd, put in place by
  `replace_messages` and announced, with the same ✂ row a turn's batch gets (R2-F3): once the change is in place,
  `Engine#announce_stored_edit` (the Place's `notice`) announces `LLMContextBatch.stored_notice`'s
  `:llm_context_edited` (`moment: "turn_end"`, `between_turns: true`; its line then the cost with "the next turn", as
  `ReviseDrop`'s), an edit's ("✂ tidy dropped 1 step · frees ~1.2k tokens. The next turn reads …") and a restore's
  ("✂ tidy restored 1 step. The next turn reads …", a `restore` group). `CardStore` keeps it as a between-turns
  entry, the page draws it as a line after the turn (live and on a reload) and the TUI prints it (on a join too). A
  plugin's restore in a turn gets its row from the turn's emit (`LLMContextBatch.notice_event`). That commit is `replace_messages`' compare-and-swap (above): the list the call
  read must still be the session's, and between turns no turn may run, else `ConversationError` `:changed`
  (`MessagesChanged`'s words) and nothing is saved (a panel command waiting on a card can outlast a queued turn). After the turn's end the edits
  share the ended turn's wipe tally. `store_answer_display` takes a plugin's copy of the answer (the same entry
  but its edits) as the answer. In the native loop (`KernelLoop#generate`) the prompt is formatted again when a
  `before_generation` hook added a batch, so the edit goes with that request, as in the ChatLoop. A command beside a running turn
  (`:beside`) is refused (its edit would be lost at the turn's end), so is a thread with neither a hook marker
  (`Context#with_event`) nor a command marker (`Context#as_command`, which `Api#each_command` wraps), and any call
  in a participant's turn. A plugin command's edit flags `Plugin::ConversationChange`, so `SessionCommands`
  answers `changed: [:messages]` (the worker saves) and closes the rollback window; an `after_turn` edit lands in
  the turn's own save.
- **Rules** (`LLMContextBatch::Guard.plugin_refusal`, `plugin_restore_refusal`): ops are `drop` and `replace` only;
  an entry another hand dropped or replaced is refused (`WorkingSetSteer::Refused` `:dropped`'s words, or "edited
  by …"); a restore takes back the plugin's own edits only ("made by …: a plugin takes back its own edits only").
- **Asks** (`Guard#plugin_ask`, through `GuardrailWiring#request_approval` as the agent's `plugin_reload` card does): a
  change to an entry that is not the model's or a tool's asks rule `llm-context-edit`; a batch with which the turn's
  plugin edits take out over half of what is sent asks `llm-context-wipe` (`LLMContextPlugin#wipe?`: what the
  conversation would send now without the plugin batches of the turn's `Tally`, the edits they replaced put back,
  against what it would send after this one; the agent's forgets are in both, a staged one as if
  applied, on copies). Both user-only
  (`Verdict::PROTECTED_RULES`, `SelfProtect::NEVER_AUTO`). A dry run asks nothing and saves nothing.
- **Log**: `llm_context_edit` / `llm_context_restore` with `via: "plugin"` and `where` (`turn`, `stored`).
- **The test kit**: `Testing::Host`'s seat runs the same `LLMContextPlugin` on the recorder's `conversation`
  (`bundle.set(conversation:)`), asks through `bundle.edit_answers` (Deny by default), loaded lazily (the kit's load
  budget, spec/samagotchi/testing/sandbox_spec.rb).

## The routes

- **Bridge** (`Bridge::EditsRoute`, feature `llm_context_edits`, `LLMContextBatch::List::FEATURE`):
  `GET /session/:id/edits` answers the list (`Engine#edits_list`: the running turn's view mid-turn).
  `POST /session/:id/edits {client_id, ops, note, dry_run, deadline}`: the sender check first (403
  `command_not_permitted`: `CommandIntake::COMMAND_REFUSED` for a sender that may send no command, the
  `:agent_line` words for an agent or chi answer), then the body (400 `invalid_request`, "not an edits request
  (…)"). A dry run answers at once (200, `Engine#edits_dry_run`: `EditsCommand.apply` on a copy of the stored
  messages, the conversation the change would find between turns; `dry_run`, `stored`, `restored`, `refused`
  `[{ref, why}]`, `what`, `restores`, `freed_tokens`, `tail_tokens`, `restore_tail_tokens`, `cost`). A change is
  queued as `POST /command` queues a line (202 `accepted`, its `command_id`): it runs as `/edits apply JSON`, minted
  with its arguments private (`QueuedCommand`), so every event, echo and log shows `/edits …` and never the JSON;
  its outcome is the command's `:command_ran`.
- **chi web** (`Web::EditsRoutes`, action `:session_controls`, as `/command`'s: owner-only; the participant gate's
  generated spec covers both rows): `GET /api/sessions/:id/edits` starts no worker. A live worker with the
  feature answers it (its own view, so the waiting forgets of a running turn are listed); otherwise, or on its
  404, chi web builds it from the worker's snapshot messages (they lag a running turn) or the session file, under
  the strategy its llm_context summary names (`WorkingSetRoutes#working_set_source`). A worker with the feature
  that fails to answer is a 502. `POST /api/sessions/:id/edits` starts the worker (a state-changing action runs the
  session; the page's question asks the worker for its numbers) and relays to the Bridge (`BridgeClient#post_edits`):
  200, 202, 400, 403 and 409 pass on as they are; an archived session is 409 first.
- **Compat N-1.** An older worker has no route: its 404 is chi web's 501 `not_supported` with the restart words
  (`BridgeClient.stale_worker_message`, "can't edit what the model is sent"); `/edits` sent as a command to it is
  `unknown_command`, which the UIs already name as an older worker's (`SessionCommandCatalog.builtin_name`). An older
  page or CLI calls neither route, and `/edits` is only one more entry in the command list a snapshot carries.
- **Guardrails.** The guardrails bundle's `chi-command-http` asks the user before a shell line posts to a session's
  `edits` route, as for `command`, `turn` and `ask` ([guardrails.md](../guardrails.md)).
- Not here: the ask road (`…/ask`) and chi's MCP server have no edit verb; `SessionAccess::Contract` lists `chi`
  subcommands and flags only, and this phase adds none (a `--remote` TUI reaches `/edits` as a command through chi
  web's `/command`).
- Specs: `spec/llm_context_batch_list_spec.rb`, `spec/edits_command_spec.rb`, `spec/bridge/edits_route_spec.rb`,
  `spec/web/edits_routes_spec.rb`, `spec/worker_spec.rb` (the sender check through a real worker),
  `spec/guardrails/shipped_bundle_spec.rb` (the rule).

## The page (messages-edit P4b)

The design is `~/.claude/plans/messages-edit.mockup.html`, sections 1 and 2.

- **The show's forms** (`LLMContextForms.build`, `llm_context_forms.rb`): a pure read like the list, so chi web
  builds it from a worker's snapshot or the session file with no worker woken. For each whole entry the view sends
  as a stub or a masked text (`LLMContextView::EDITED`), the text the model reads; for each tool result's run, its
  stub (`text`), the line a dropped step's note adds after it (`added`, with `for`: the edits it speaks for), or
  `left_out`; each with its edit's place in the list (`edit`, `order`, `who`, `kind`). The texts are
  `LLMContextView#messages`' own. `Web::MessageDisplay#messages_for_display(forms:)` puts them on the items:
  `ref` (`LLMContextRefs.entry_ref`, a step's `step_ref`) and `llm` on each item, and a step's rows' `marks[id].llm`.
  The show's JSON gets `edits: {count, stubs, waiting}` (the chip's numbers).
- **Refs always, forms only with a saved edit** (messages-edit P4c: the pill names any entry). Every item gets its
  `ref` and every tail read (the Bridge's `tail_frame`, chi web's `?tail=1`) its `refs`, edits or not. Without a
  saved edit (`LLMContextEdit.saved_in?` false) no `llm` and no `edits` are added. A participant's show passes none
  of it on (`Web::ParticipantView`'s lists are unchanged; their tail read builds its own answer, no refs).
- **The page**: `llm_forms.js` draws the forms inside the items already there (`turn_html.js`: an answer's form after
  its original, whose rendered html stays the bubble's own children as in Everything, its plain text in a
  `display: contents` `span.llm-orig`; a message's and a note's form after their text, a row's form before its output); no new child of
  `#history`. `llm_view.css` hides them in Everything and shows them in place of the originals under
  `body.llm-model`. A dropped step that keeps its calls carries its form on the step item and shows it in place of its text, thinking and summary. `llm_view.js` is the switch (a class, the session's `chi_llm_view` key, the pinned line
  `#llmViewLine` above `#history`), `edits_chip.js` the ✂ chip (`BAR_ITEMS` key `edits`, a ⋯ row on a phone),
  `edits_panel.js` the list (`GET …/edits` at each open; Restore sends `/edits restore ID`), `edits_wiring.js` wires
  them (the owner's page only). Details: [web-frontend.md](web-frontend.md) ("The two views and the list of edits").
- Specs: `spec/llm_context_forms_spec.rb`, `spec/web/session_show_edits_spec.rb`, `spec/bridge_spec.rb` (the tail's
  refs), `spec/web/participant_view_spec.rb`; `spec/web/public/llm_forms.test.js`, `edits_chip.test.js`,
  `edits_panel.test.js`, `llm_view.test.js`; the e2e "the Model's view shows a forgotten step's note…".
- **Asking from the page** (messages-edit P4c, mock-up sections 3–5): the selection bar's "Don't send to the
  model…" names the entry by its `ref` (a row by its output id, or its step), asks the worker for the cost with
  the route's dry run, and runs `/edits drop REF "NOTE"`; on an entry already not sent it reads "Not sent: show
  the edit". "Show in the conversation" walks the edits in force by their order number. Details:
  [web-frontend.md](web-frontend.md) ("Asking from the page, walking through the edits"). Specs:
  `edit_ask.test.js`, `edits_walk.test.js`, `annotate_bar.test.js`, `session_view.test.js`; the e2e "dropping an
  answer from the selection bar…".

## chi's own drop: after a Revise (messages-edit P6)

After you Revise an answer, its old version is not sent to the model any more (`ReviseDrop`, `revise_drop.rb`).
With chi's own cut (below) it is one of the two edits chi makes by itself, with the forget setting off too (a drop is always on), and it asks nothing.

- **When.** In `Engine#end_turn`'s event step, right after `TurnStages::VerifyAnchors#stamp_opening` returns the
  turn the Revise revised (`Engine::VerifyPart#stamp_turn_opening`): only a completed Revise turn with an answer
  has one. A canceled, failed or empty Revise, and a draft no prompt carries, have no anchor: nothing is dropped.
  A Revise that stops at its step limit ends as "completed" (`exhausted`) and may keep its stamp (the page folds
  the old version), but it drops nothing: `end_turn` passes `exhausted:` and `ReviseDrop` also refuses a Revise
  turn whose last answer is a step (`LLMContextView.step?`). A Continue of such a turn is a new turn, not a Revise
  (`ContinueOffer` runs it with no `revises`), so the old answer stays sent, though the page shows that version
  folded; drop it with `/edits drop` if it should go. A later Revise of the stack's top drops that top's answer
  (the continued one), not the older version.
  The drop lands on the messages the turn keeps, before they replace the session's, where the staged edits of a
  turn land too.
- **What.** One `LLMContextBatch` drop of the revised turn's final answer (`AnswerTail.turn_slice` of that turn,
  never `AnswerTail.find`'s fall back to the newest answer), `by: "chi"`, note `revised in turn N` (N: the Revise
  turn's number, `LLMContextListing.turn_numbers`, as the list numbers turns). The model reads
  `(dropped by chi: revised in turn N)` in its place. Not the revised turn's opening (your message) and not its
  steps: they stay sent, as the new answer builds on that work. A re-targeted draft drops the stack's top (a v3
  drops v2's answer; v1's was dropped by v2). An answer that holds a drop already is left as it is; an agent's
  forget on it goes into the drop's `was`, and Restore puts it back. The edit goes on a copy of the answer's entry,
  so a `!rollback` checkpoint keeps the old answer sent.
- **The cost.** No card. The turn's ✂ row at its end (`:llm_context_edited`, `moment: "turn_end"`, its `batches`
  naming chi's batch) says it: `✂ chi dropped 1 answer · frees ~1.2k tokens. The next turn reads what comes after
  the first change again (about 74k tokens, ≈$0.37).` (`LLMContextNotice`'s line, then
  `LLMContextBatch::Guard.cost_sentence` with the turn's price). The log has one `llm_context_edit` record
  (`via: "revise"`, `by: "chi"`, `batch`, `refs`, `what`, `freed_tokens`, `tail_tokens`, `sent`, `turn_id`,
  `revised`, `model`). A failure is logged (`revise_drop_failed`) and never breaks the turn's end.
- **After it.** It is in the list like any edit, under the Revise turn ("chi · 1 answer · revised in turn 8"); you
  restore it with Restore or `/edits restore ID`, and then both versions are sent. The agent may neither forget nor
  restore it ("dropped by chi": `WorkingSetSteer::Refused` names any maker that isn't you). As a drop it is
  hidden from the side requests too (`LLMContextView.side`), and a saved recap that covers the old answer is
  discarded and asked for again (`Engine#discard_recap_of_hidden`: one recap request).
- **The page.** "Show in the conversation" of this edit lands on the old answer inside the folded version:
  `history_reveal.js` unfolds the version's stub in place (not saved), as any jump into a folded version does.
- **An older chi** that runs such a session doesn't know the whole-entry key (`"self"`): it sends the old answer
  again, as before this change, and its native loop's save drops the edit (design 10 of the plan).
- Specs: `spec/revise_drop_spec.rb`, `spec/engine_spec.rb` ("a Revise turn's stamp"),
  `spec/web/public/edits_walk.test.js`.

## chi's own cut

The second edit chi makes by itself (`LLMContextCut`, `llm_context_cut.rb`): old tool outputs are sent as short
pointers when the next request wouldn't fit. The user's side is in
[configuration.md](../configuration.md#llm-context-chis-own-cut).

- **When.** One `LLMContextCut::Trigger` per run (`ToolHost#llm_context_cut`, nil under `llm_context.cut: off`; no
  `llm_context` at all counts as `window`), asked by `LLMContextPass` for both loops: in `#prepare` after the
  waiting trims went in, and in `#after_overflow` after a refusal. `.limit` is the smaller of the window less the
  answer's room (`min(32_768, 20 %)`) and, under `budget`, the budget; the smaller one is the reason the row names. An
  unknown window gives no limit, a refusal needs none. It never reads `LLMContextOverflow`'s pending flag, which
  outlives a rolled back turn. A request asked again is not cut again, so a step has one retry.
- **What** (`.plan`, pure). The base is the limit, or the request's size when that is smaller or no limit is known. The
  newest steps whose outputs fit 15 % of it stay, at least 5. What frees less than 20 % of it is a *hold*: nothing
  changes. After a refusal a plan that would hold keeps only the last step and has no minimum. An output with any edit
  on it is skipped, so one cut before never counts again: the next cut needs new outputs.
- **How** (`.make!`, `ToolHost#cut_llm_context!`). The whole texts go to `tool_output/cut/`
  ([tool-output-limits.md](tool-output-limits.md)); an output whose file can't be written stays whole. Then one
  `LLMContextBatch` of kind `:cut` (`LLMContextEdit::CUT`, by `chi`, applied at once, each output's own text), a system line
  on the tail (kind `context`), the ✂ row, and one `llm_context_cut` log record (`why`, `limit`, `before`, `after`,
  `freed`, `tail`, `outputs`, `kept_steps`, `protected`…; a hold: `outputs=0 held=true`, once when it starts).
- **Who reads what.** The pointer is sent under every strategy (`ALWAYS_SENT`), but it hides nothing: side requests
  (the recap, `/btw`, a fork) read the whole text (`LLMContextView.side`). `/edits` lists it as `shortened by chi`, one
  id for the whole cut; a drop on a cut output keeps the cut under it (`was`). `/edits` and its route don't take
  `cut` as an op. In the working set a cut read counts as forgotten.
- **Undo and rollback.** Restore takes the whole cut back; still over the limit, the next request makes the same bytes
  again (a pointer holds no time, id or count). The edits are on the turn's own copies of the entries, so a failed
  turn's rollback takes them with it; the files stay, harmless.
- **loop-guard** asks what is still sent before a deny: a call whose results were cut may run again.
- **A participant** gets no row, as for every ✂ row; **a fork**'s pointers name the parent's folder, as its
  `tool_output` paths do.
- **An older chi** doesn't know the kind: it sends the outputs whole.
- Specs: `spec/llm_context_cut_spec.rb` (the rules), `spec/llm_context_pass_spec.rb` (when),
  `spec/llm_context_cut_turn_spec.rb` (whole turns on the chat, Messages and native loops).
