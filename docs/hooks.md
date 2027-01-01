# Hooks

Samagotchi supports pluggable Ruby hooks that fire at key lifecycle points
during agent turns. Hooks let you add external tooling (CI checks, logging,
analytics) or in-process verification (test gates, policy checks).

A bundle can go further with a plugin: slash commands and tools as well as
hooks. See [Plugins](plugins.md).

## Configuration

Add a `hooks:` section to your global config file (`$XDG_CONFIG_HOME/samagotchi/config.yml`, `$XDG_CONFIG_HOME`
defaulting to `~/.config`):

```yaml
hooks:
  hooks_dir: "~/.config/samagotchi/hooks/"
  session_start:
    - path: "analytics.rb"
      on_error: log
  before_turn:
    - path: "audit.rb"
      on_error: skip
  after_tool_call:
    - path: "metrics.rb"
      on_error: skip
```

Each event key holds a list of entries. A `hooks:` that isn't a mapping, or an event key that isn't a list
(`before_turn: guard.rb`), warns at each start and loads nothing for it; an empty key loads nothing, silently.
An entry that isn't a mapping (`- guard.rb`) or has no `path:` warns the same way, naming it
(`hooks.before_turn[0]`, counted from 0), and is skipped alone: the key's other entries load.

## Plugin Format

Each plugin is a `.rb` file in the hooks directory. The class name must match
the filename (snake_case → PascalCase):

```ruby
# ~/.config/samagotchi/hooks/metrics.rb
class Metrics
  def call(event)
    # event is a Hash — you can read or mutate fields
    tool = event[:tool]
    output = event[:output]
    # ... record metrics, log, etc.
  end
end
```

The plugin class must respond to `#call(event)` — duck-typed, no base class required.

## Hook Events

| Event | When it fires | Event payload |
|-------|--------------|---------------|
| `:session_start` | The first turn this chi process runs for the session (so again after `--resume`, a worker that idle-exited and woke, or a restart) | `{ type: :session_start, session_id: "..." }` |
| `:before_turn` | Before each turn starts | `{ type: :before_turn, session_id: "...", prompt: "..." (nil on a continue), resumed: true \| false (true on a step-limit Continue, which resumes the run before it; false on every other turn, a reminder's or a wake's too), messages: [...] (the history before this turn) }` |
| `:after_turn` | After a turn completed or was stopped once the model was asked (not after one that failed, was cut short by an interrupt signal (SIGINT), or was stopped before its `:before_turn` hooks) | `{ type: :after_turn, status: "completed" \| "canceled", present: (see [Presenting the answer](#presenting-the-answer-display-only)), refs: (see [Refs on the answer](#refs-on-the-answer-display-only)), messages: [...] (the conversation the turn stored; a cancelled or empty turn ends it with a `kind: turn_note` system message, and a context line is `kind: context`, see [sessions.md](sessions.md#notes-a-turn-leaves-for-the-model); on the native loop the last model message still holds its thought block until the next turn), answer: "..." (the answer's text with no thought block; nil for a stopped turn or one that ran out of steps; needs chi newer than 0.148.0) }` |
| `:before_generation` | Before each LLM API call (both loops), before its `:generation_started`: the hook's time (a question it waits on) isn't the generation's | `{ type: :before_generation, iteration: N }` |
| `:after_generation` | After LLM returns (both loops); not after a generation a hook cut (`stop_generation`) | `{ type: :after_generation, iteration: N, response: "...", messages: [...] (the conversation as sent) }` |
| `:generation_progress` | While the response streams, in batches (see [Watching the stream](#watching-the-stream)) | `{ type: :generation_progress, iteration: N, thinking: "..." (new since the last fire), text: "..." (new visible text), thinking_chars: N, text_chars: N (this generation so far), elapsed_ms: N, restarted: true (only on the first fire after a dropped stream or a too long request was asked again) }` |
| `:before_tool_call` | Before tool dispatch (and before `tool_call_started`) | `{ type: :before_tool_call, iteration: N, call: {...}, params: "..." (the call's one-line preview; nil when it has none, such as a plugin's tool without one), guardrail: Verdict, context: {...}, targets: {...}, blocked: false, block_reason: nil }` |
| `:question_asked` | A question of the model's own (`ask_user_question`) or an approval of its tool call is about to open, on the turn's thread (not a hook's or plugin's `ask_user`, a relayed delegate approval, the step-limit question, a `--non-interactive` run or a stored approval: none of those fire it) | `{ type: :question_asked, kind: "question" \| "approval", text: "..." (the reply that asks, as the lead-in bubble shows it: no thoughts, no tool-call markup), question: {...} (the question's fields, frozen: question/options/header…, an approval's approval: facts too; no id yet), refs: (see [Refs on a question](#refs-on-a-question-display-only)) }` |
| `:after_tool_call` | After tool execution | `{ type: :after_tool_call, iteration: N, tool: "read", output: "..." (the text the model gets: capped at max_tool_output_chars (a memory_read's cap is memory.read_max_chars, 0: none); a cut one has a [cut: …] line, at its end, or for an execute result between its head and its tail, the whole output saved in the session's tool_output/ folder, as a web_fetch's is), status: "ok" \| "error" \| "blocked" \| "stopped", call: {...} (the call that ran, as the gate left it), elapsed_ms: N (the tool's own run, without an approval wait; nil for a denied call), result: "..." (the tool's own text: no "[read]" lead, no "ran as:" line, never cut), tool_id: "t41" (the output's id in the conversation, a `ctx.conversation` ref; left out when the run has none) }`; `stopped` is an `execute` that a stop killed, or an `execute` or `task_create` it kept from starting (the user's Stop, a signal to chi or a session stop), and a `task_wait` the turn's Stop ended (the task runs on) or whose task was stopped. Match on `result:`, not `output:`: it is what the tool said (`Error: command timed out after 120s` for an execute killed at its limit in kill mode, `Samagotchi::Tools::Execute::TIMEOUT_PREFIX`; `Still running at the 120s limit: …` for one handed over as a task, `Samagotchi::Tools::Execute::HANDED_OVER`) |
| `:session_end` | After each turn `:after_turn` fires for, after it (turn-level lifecycle) | `{ type: :session_end, session_id: "..." }` |
| `:participants_changed` | In a session's worker: someone joined (invited) or left (revoked, expired) since the worker's last look at the session's grants (on its idle tick, about every 5 s), and once at the worker's first look with nobody joined or left (the participants bundle says its chip then). A cap change alone doesn't fire it | `{ type: :participants_changed, session_id: "...", participants: [{id:, name:}] (the active ones now), joined: [{id:, name:}], left: [{id:, name:, reason: "revoked" \| "expired"}] ([] both at the first look) }` |
| `:peer_wait_ended` | Between turns, in a session's worker: its `/<peer> pair` wait ran out with no peer (`PeerWaitExpiry`; the peer bundles say so with `ctx.notify`) | `{ type: :peer_wait_ended, peer: "claude", session_id: "...", minutes: 10 }` |

Every event also carries the hook runtime (next section): `hook:` (the label
of the hook about to run) and the callables `notify:`, `ask_user:`,
`stop_turn:`, `steer:`, `stop_generation:`.

An event's own keys are the keywords of its builder in `Hooks::Payloads` (`lib/samagotchi/hooks/payloads.rb`); an optional keyword is a key that is there only sometimes.
What each key holds (the kind of value, the words of `status:`, where nil is possible) is `Payloads::VALUES` in the same file.

`messages:` is a **read-only copy**: a frozen array of copied message hashes
(`{role:, content:, …}`: those two always, `kind:` sometimes; the other keys are
chi's own). A hook that mutates it, or its strings, gets
undefined behaviour. `:before_tool_call` carries no messages (the gate stays
cheap). An entry you or a plugin hid or masked (a drop or a replace of the
conversation) comes as the model reads it, marked `hidden: true`, and a
dropped step's entries come empty, marked `left_out: true`
([llm-context-forget.md](internals/llm-context-forget.md), "Hidden or masked text").

## Participants' turns

A [participant's](internals/participants.md#turns) turn fires the same hooks, and
every event of it carries `author: "p:<id>"` (the owner's carry no `author:` key, as before); a plugin reads the
same as `ctx.turn_author` (nil for the owner's turns and between turns). `author:` comes from who wrote the turn. **A hook runs with the owner's power whatever the
author**: it may read, write and run what the owner's chi may, and `notify`, `ask_user` and `steer` reach the
owner. A bundle that acts on a turn's text (a prompt rewrite, a fetch of what it names) should check `author:`
first: the text may be a participant's. The participant's boundary (the pair one) checks a tool call
after the hooks, on the call they leave.

## What a hook can do: the runtime

Besides reading (and, on `:before_tool_call`, voting on) its event, a hook
can talk to the user, and to the running turn, through the callables the
registry puts on every event (`stop_generation`, the fifth, is in
[Watching the stream](#watching-the-stream)):

```ruby
class Watchful
  def call(event)
    case event[:type]
    when :after_generation
      # One line in the attached TUI and the web ("<bundle>> text",
      # or "hook> text" for a config hook); level: :warn colours it.
      # fallback_for: :display marks a line a UI that renders the answer's
      # display may leave out (below).
      event[:notify].call("the model repeated itself", level: :warn)
    when :before_tool_call
      # A single-select question through the question flow (the attached
      # TUI, the web); returns {selected: [...], freeform:, selected_indices:}
      # or nil when there is no one to ask (--non-interactive), the
      # question was dismissed, or the options (or effects) were invalid.
      # effects: says what an option does for a parent agent's answer (see
      # below): Run lets one call through, so it is :permit.
      answer = event[:ask_user].call(question: "#{event[:call][:name]}: #{event[:params]}\nRun it?",
                                     options: ["Run", "Deny"], header: "my guard", allow_freeform: false,
                                     effects: { "Run" => :permit, "Deny" => :deny })
      event[:guardrail].deny!("the user said no") unless answer&.dig(:selected)&.first == "Run"
    when :before_generation
      # Cancel the running turn: a warn notice with the reason, then the
      # turn ends as cancelled (hook). From :before_tool_call it also denies
      # that call, and the rest of the batch is denied; from :after_turn or
      # :session_end it does nothing (false).
      event[:stop_turn].call("too many iterations without progress") if event[:iteration] > 20
    when :after_tool_call
      # Put text into the running turn, as the user's steering does: at the
      # loop's next boundary it joins the conversation as its own user
      # message, and every UI shows a nudge line ("<bundle> nudged: …").
      # True when queued; false with no turn, and from :after_turn or
      # :session_end. A steer that arrives after the model's final answer is
      # dropped (logged), not merged: it never keeps a finished turn going.
      event[:steer].call("Say briefly what you have found so far.") if event[:iteration] == 30
    end
  end
end
```

**Tag the options that spend or permit.** A question can be answered by a
parent agent (`chi answer`, a piped `chi --attach`), and
`guardrails.parent_answers` (or the session's own, stricter one) decides which options it may pick by their
`effects:` (label => effect): `:spend` (more time or money: a Continue),
`:permit` (one call), `:permit_wide` (more than one), `:deny` (a Stop or a
Deny); an option left out is a plain `:answer`, which a parent may always
pick. A label the options don't have, or an unknown effect, makes the call
nil (warned), like bad options. Text alone and a dismissal always pass for a
parent (the worker takes text alone even with `allow_freeform: false`), so
they must never spend or permit. See
[Guardrails](guardrails.md#answers-from-a-parent-agent). `effects:` needs a
chi newer than 0.85.0 (an older one raises on the keyword).

`event[:hook]` is the label the notices carry: `plugin.rb (bundle
known-names)` for a plugin's `chi.on` hook,
`audit.rb (config)` for a config hook,
`turn hook` for one registered at runtime.

`event[:notify]` also takes `fallback_for:`, what the line stands in for, so
that a UI that already shows it can leave the line out. The main value is
`:display`: the line repeats what the hook's
[`event[:present]`](#presenting-the-answer-display-only) display shows (its
links), for a UI that doesn't render that display. The hook never names a UI;
each decides by what it renders. The web with markdown on (`web.markdown` and
the commonmarker gem) leaves such a line out, live and after a reload; with
markdown off it shows, as it does in the attached TUI and
`chi -p`, which print the answer as text (in the web its http(s) URLs are
links, as in any hook's notice line). The log keeps the line with
`fallback_for=display`. `:editor` marks a line that names a file the viewer
could open from a ref in its editor: the web leaves it out for a viewer on
this machine with `web.editor` set, and every other UI and viewer (a phone,
the terminals) shows it. Name only a file the page shows as a ref (one a
tool row touched): a loopback viewer with `web.editor` set never sees the
line, so a file it can't open from a ref would be lost to it. Another value,
or none, shows the line everywhere.
Mark a line only when the display really shows all of it (source-links marks
its note only when the answer links every URL the note names). It needs chi
0.35.0: an older chi's `event[:notify]` raises `ArgumentError` on the keyword,
so a bundle that passes it sets `requires_chi: ">= 0.35.0"`.

A steer is saved in the session as `{role: "user", kind: "steer", source:
"<bundle>", content: "…"}`, its text raw. The model reads it as a user turn
led by one line naming the sender: `[Steer from the <bundle> plugin,
mid-task. Follow it; if it asks for nothing, carry on with the task.]`.
Its `source` is the hook's bundle (a config or turn hook's label otherwise):
`HookLabel.source` reads it from a bundle hook's label (`<file> (bundle
<name>)`), as `SessionStats` does for hook notices by bundle.
Lines typed into a running turn are saved as `{role: "user", kind: "input",
content: "…"}`: part of that turn, not a turn of their own. They carry a
`source` when they are not the user's own: `chi_send` (`chi send -m`),
`parent_agent` (a delegate's follow-up), `plugin_send` (`ctx.sessions.send`),
or `automatic:<client id>` for a client id chi doesn't know (an unknown sender
is never taken for the user). The model reads them with the same kind of
header (`[Steer from the user, …]`, `[Steer sent with chi send, …]`, and so
on; `[Automatic input from <client id>, sent mid-task; not your user's
message. …]` for an unknown one).

Timing: a notice from `:after_turn` or `:session_end` shows after the turn's
end line. In chi web a line shown on its own (not a row of a step) sits in a closed notes row with the other
background items beside it, `▸ 2 notes · source-links, skills`; a `level: :warn` line marks the row `⚠ 1`. A question from `:before_tool_call` shows **before** the tool
line (the gate runs first), so its text should name the call. The notices
are also logged (`turn` tag, `hook_notice`).

## Watching the stream

`:generation_progress` sees a model response **while it streams**: the
thinking and the visible text, on both the raw-prompt path (llama.cpp
`/completion`) and the chat path (`api: openai`). It fires
for the turn's own generations only (not a plugin's `ctx.ask_model`, not a
recap).

When it fires: once 2000 new chars (thinking + text) are pending, or once a
second has passed since the last fire with anything pending. It is checked
as each chunk arrives (there is no timer), so a silent stream fires nothing.
There is no fire at the end of a generation (`:after_generation` sees the
whole response), and none after the turn or the generation was cancelled.
A 240k-char thinking gives about 120 fires.

`thinking` holds what the model streamed as thinking: `reasoning_content`
on the chat path, a Qwen `<think>` block or a Gemma 4
`<|channel>thought … <channel|>` block on the raw-prompt path. Some
thinking arrives as `text` instead: a chat provider's that puts `<think>`
inside the answer's content. Tool-call bodies are left out of `text`. With streaming off
(`stream: false` on a chat host) there are no chunks, so no fires.

When a stream drops mid-generation, the step is asked again and streams
from the start (a `:generation_retrying` event with `restarted: true`);
what the dropped attempt streamed is void. The first `:generation_progress`
fire after that carries `restarted: true`; later fires, and fires after a
normal start, carry no `restarted` key. A request the host refused as too
long and chi asked again, trimmed, restarts the same way (`reason:
"context_overflow"` on the event), without a second `:before_generation`. A watcher of the stream starts
over on it: the thinking a dropped attempt streamed is no part of this
generation's, and counting it would read a re-thought opening as a repeat.

**Keep it fast.** The hook runs on the turn's thread, inside the HTTP read:
while it runs, tokens wait in the socket (nothing is lost). A hook over
100 ms logs `stream_hook_slow` (warn, with its label and the ms) once per
turn. Don't ask questions or call the model from it: `event[:ask_user]`
returns nil at once here, and `ctx.ask_model` would hold the stream for its
whole answer. A hook that never returns hangs the turn, as any hook does. A
plugin's block that raises is logged (`plugin_hook_failed`) at most once a
minute, and its first failure in a worker shows once in every UI.

Any other hook that takes 1 s or more logs one `slow_step` record (info, tag
`plugins`): `bundle=` (`config` for a config.yml hook, `turn` for a turn's
own), `work=hook`, `step=` its event and `ms=`. The time it waited for an
answer to `event[:ask_user]` or `ctx.ask_user` is not counted; a
`ctx.ask_model` or `ctx.judge` is. The github-pr bundle writes the same record
for a slow `git` or `gh` of its own: `work=` `setup`, `hook` or `background`,
`step=` which command, and `result=` `ok`, `failed` (also `gh`'s normal "no
pull request" exit) or `timeout` (killed after 20 s).

Two ways to act:

- `event[:stop_turn].call(reason)`: as anywhere, a warn notice and the turn
  ends cancelled (hook). The socket closes at once. For a script such a turn is
  no success: `chi -p … --non-interactive` exits 1 with who stopped it and why
  on stderr, and so does a `chi -p` with input from a pipe
  ([cli.md](cli.md#entrypoint-scenarios)).
- `event[:stop_generation].call(reason)`: cut **this generation** only. The
  turn goes on: the model is asked again with a hidden note ("your last
  reply was cut off by <bundle>: <reason>. Don't start the same reasoning
  again; …") at the retry temperature, and the UIs print `↻ cut by
  <bundle>, asking again (1/1)`. True when a streaming generation was cut
  now; false with none streaming, once it was cut, after a cancel, and from
  `:after_turn` / `:session_end`.

What a cut is, in detail:

- It is an empty answer made early: it uses the `retry.empty_answer` budget
  ([configuration.md](configuration.md#llama-network-retry-behavior)). With
  no retry left (`retry.empty_answer: 0`, or already used) and nothing
  queued, the turn ends cancelled (hook): "■ turn stopped by <bundle>", the
  same as after a `stop_turn`.
- It shows nothing by itself: post your own notice (`event[:notify]`) to say
  why. The bundle and the reason go into the note the model reads and the
  log (`generation_stopped`).
- Queued input (the user's line, or a hook's `steer`) goes in place of the
  hidden note, also once the retry budget is spent, and spends no retry;
  then there is no `↻` line.
- The cut generation is not kept: its thinking and any visible text it had
  streamed go with it (the retry answers anew). `:after_generation` doesn't
  fire for it, and its token usage is lost (the stream never sent its last
  chunk). A client that joins the running turn still sees its thinking in
  the turn so far until the turn ends.
- A Stop from the user right after a cut is a plain cancel.
- A cut for a message (one sent as a cut, `/cut TEXT` or `chi send --cut`,
  into a generation that has streamed only thinking for `steer.cut_after`
  seconds, per host/model: `steer_cut_after`; other messages go in at the next step and never cut)
  is not a plugin's cut: it sends no hidden note and spends no retry; the
  message goes in and the UIs print `↪ cut in for your message`. The
  stream's `generation_completed` says `stopped_by: "steer"`, and
  `stop_generation` returns false for a generation a message already cut.
  A plugin's `steer` never cuts.

## Presenting the answer (display only)

`:after_turn` carries one more callable, `present:`. It changes how the
turn's answer is **shown**, never what the model said: the block gets the
current display text (the answer's content until a hook changed it) and
returns the new one.

```ruby
class Shout
  def call(event)
    return unless event[:type] == :after_turn

    event[:present].call { |text| text.gsub(/\bTODO\b/, "**TODO**") }
  end
end
```

- The result is kept as `display` on the answer's model message in the
  session file. The model never sees it: the prompts and chat requests take
  the fields they send, and the copies of the conversation given to hooks
  (`messages:`), plugins (`ctx.messages`) and the recap leave it out.
- Calls chain in hook order (bundle hooks by priority, then config hooks,
  then turn hooks): each block gets what the one before returned. The call
  returns the display text after it.
- A block that raises, returns something other than a String, or returns
  more than 200 000 characters leaves the display as it was (logged as
  `present_rejected` with the hook's label).
- It works on the stored conversation's last message only when that is the
  model's answer: after a cancelled, failed or empty turn there is none, and
  the call returns nil without running the block.
- **The web** renders `display` instead of the answer (markdown, sanitised
  like every answer: raw HTML is escaped, only http(s)/mailto links are
  kept), on a live turn and after a reload. Its copy button copies the
  display text. The page learns about it from an `answer_display` event
  that comes after `turn_completed` (the hooks run after the turn ended).
- **The terminal** (the attached TUI, a `--non-interactive` one-shot) has printed the answer by then
  and does not change it; use `event[:notify]` for something it should show.

A plugin gets the same from `chi.on(:after_turn) { |event, ctx| event[:present].call { … } }`.

## Refs on the answer (display only)

`:after_turn` also carries `refs:`, a callable that attaches a **ref** to the
turn's answer: a thing the answer mentions (an issue, a file, a commit) as
data, with links to open it. Like `present`, it is display only.

```ruby
class JiraRefs
  def call(event)
    return unless event[:type] == :after_turn

    answer = event[:messages].last
    return unless answer && answer[:role] == "model"

    answer[:content].to_s.scan(/\b[A-Z][A-Z0-9]+-\d+\b/).uniq.each do |key|
      event[:refs].call(match: key, kind: "issue", target: { id: key }, label: key,
                        actions: [{ id: "open", label: "Open in Jira", url: "https://jira.example.com/browse/#{key}" }])
    end
  end
end
```

- The call: `event[:refs].call(match:, kind:, target:, label: nil, actions: [])`,
  keywords only (String or Symbol keys inside `target` and `actions`).
  - `match`: the text in the answer the ref stands for (at most 500 characters).
  - `kind`: a short lowercase word (a letter, then letters, digits, `_` or `-`; at
    most 32 characters). `"file"` takes `target: {path:, line:, end_line:}`
    (the lines optional); the path is absolute or relative to the session's
    folder, and must be **under** it (its own spelling or its real path:
    `/tmp/x` or `/private/tmp/x`), as a plugin tool row's file refs
    ([plugins.md](plugins.md)): a file elsewhere is refused. It is kept under
    the folder's real path. Any other kind (`"issue"`, `"commit"`, …) takes
    `target: {id:}`.
  - `label`: what a UI shows for it (optional, at most 200 characters).
  - `actions`: links a UI offers on top of the kind's own, each
    `{id:, label:, url:}`; http(s) URLs only, with a host, without userinfo (`user:pass@`),
    at most 8, opened in a new tab.
- It returns `true` when the ref is kept (or was there already: a duplicate
  is kept once), `false` when it is refused, and `nil` when the turn has no
  answer (as `present`: after a cancelled, failed or empty turn) or the call
  comes after the hooks ran (a plugin that kept `event[:refs]`: the refs are
  stored by then).
- Caps: 200 refs and 256 KiB (the list's JSON) per answer; an action's id
  at most 64 characters, its label 100 and its URL 2,000; a target id 200, a path
  4,096. They are stable for bundles, as the call itself is: a hook that must fit
  a text to one keeps the number itself (no constant of chi's to read).
- A refused ref is logged as `refs_rejected` with the hook's label and the
  reason, each reason once per hook per answer (the same again is logged at
  debug with its count). The call never raises into the hook.
- Refs are independent of `present`: a rejected `present` keeps them, and a
  ref whose `match` isn't in the shown text is still stored (a UI drops it).
- They are kept as `display_refs` on the answer's model message in the
  session file, next to `display`, and the `answer_display` event says how
  many (`refs: N`). The model never sees them (as `display`), and a fork
  (`chi.sessions.fork(messages: ctx.messages)`) starts without them.
- **The web** pairs each ref with the shown answer (its rendered markdown,
  or the `present`ed display), live (with the turn-end read when the refs
  are stored by then, else on the `answer_display` event) and on a reload. It looks, over all the answer's refs, for:
  1. a link whose href is one of the ref's action URLs;
  2. else a link whose text is `match`;
  3. else `match` as a whole word inside one run of plain text (not in a
     code block or another link), or an inline code that is `match` alone.
     The word's edges are checked within that run only: text in the next
     element doesn't count (`JIRA-1<em>2</em>` pairs `JIRA-1`).

  The ref binds every occurrence its first finding step finds (a ref paired
  with its link leaves a plain mention of the same text alone); a ref
  nothing pairs is dropped. Markdown changes text: `__init__.py` renders
  bold, escapes and entities differ, a match across emphasis or code isn't
  one run, so keep a markdown link to the ref's URL, or match the rendered
  text. The ref's actions join its menu (a link's own target is labelled by
  the action with its URL); a `file` ref keeps the editor, show-in-turn and
  copy targets; `label` is its hover title when it differs from the text.
  **Terminals** ignore them.

A plugin gets the same from `chi.on(:after_turn) { |event, ctx| event[:refs].call(…) }`.

## Refs on a question (display only)

`:question_asked` carries `refs:` too, for the reply that asks the question: a
ticket the model names while it asks is a ref while the question waits, when
the user needs it.

```ruby
class JiraQuestionRefs
  def call(event)
    return unless event[:type] == :question_asked

    event[:text].scan(/\b[A-Z][A-Z0-9]+-\d+\b/).uniq.each do |key|
      event[:refs].call(match: key, kind: "issue", target: { id: key }, label: key,
                        actions: [{ id: "open", label: "Open in Jira", url: "https://jira.example.com/browse/#{key}" }])
    end
  end
end
```

- The call, its return values, the checks and the `refs_rejected` log are
  [Refs on the answer](#refs-on-the-answer-display-only)'s, with lower caps:
  50 refs and 32 KiB per step. `nil`: the turn has no model step to attach to,
  or the call came after the hooks ran.
- They are kept as `display_refs` on the step's model message (the one that
  asks; in the session file after the turn, a cancelled one too) and go on the
  pending question as its `refs` (the `question_requested` event, the session
  file while it waits, the saved question card). A second question in the same
  step adds to the step's list, and its pending question has the whole list.
  The model never sees them.
- The web checks them again wherever a saved one reaches it (the pending
  question, a saved card, the history), as an answer's, and pairs them as an
  answer's (the three passes above) in: the lead-in bubble while the
  question waits (its raw text, then again once its markdown is in), the
  card's question text, the answered card's kept reply (raw, then its
  markdown when opened; never its one-line summary copy), and that step's
  text in the history, live (at the turn's end) and after a reload. A ref
  whose `match` is only in the question's text pairs there alone; the step's
  text drops it. **Terminals** ignore them.
- **Its time is the question's wait**: the hooks run before the question
  opens, so a slow one delays it (and counts in `ask_user_question`'s
  `elapsed_ms` and an approval's `waited_ms`). A hook that raises is logged and
  the question opens with the other hooks' refs. With no hook on the event
  nothing is built.
- Don't ask from it: `event[:ask_user]` (and `ctx.ask_user` in a `chi.on`
  block) returns nil at once here.
- Needs chi newer than 0.97.0: set `requires_chi`.

A plugin gets the same from `chi.on(:question_asked) { |event, ctx| event[:refs].call(…) }`. The bundle test
kit fires it as chi does: `bundle.question_asked(text, kind:, question:)` returns the refs the step gets
([plugins.md](plugins.md#testing-a-bundle-experimental)). The shipped source-links bundle subscribes (its
sources' refs in the reply that asks, and in the question's text and options).

## Settings

A hook class (a config hook's; a plugin's class the same way, [plugins.md](plugins.md)) whose `initialize` takes an argument gets its settings: **one
positional Hash with string keys** (`def initialize(settings = {})`;
`initialize(**kw)` is not supported). A class whose `initialize` takes none
is built bare. Defaults belong in the hook.

```yaml
bundles:                 # per bundle, by name, for its plugin
  known-names:
    names: [jonathandoe]
    mode: reject
hooks:
  before_tool_call:
    - path: my_guard.rb  # a config hook: its entry's settings
      settings: { threshold: 2 }
```

Two config entries for the same file with different settings get two
instances. A running worker reads config at start (restart it after a
change), as for every hook.

## Error Handling

- `on_error: "skip"` (default): silently ignore hook failures
- `on_error: "log"`: emit a `warn` message to stderr
- `required: true` (config hooks): the hook is a guardrail. If it fails to load
  (missing file, syntax error), chi denies every tool call and says why; if it
  raises as a `before_tool_call` hook, that call is denied. See
  [Guardrails](guardrails.md#failing-closed).
- A plugin's `chi.on(:before_tool_call, on_error: :fail_closed)` (chi 0.157.0 or newer) is
  the same for a bundle: a raise denies that call, and a plugin its manifest
  marks `required: true` that fails to load denies every call. See
  [plugins.md](plugins.md#a-guard-that-fails-closed-on_error-fail_closed).

A hook that fails to load is reported as a `[samagotchi:hooks]` warning and
once in the UI.

Hook failures never break the engine loop — each hook is wrapped in its own
try/catch.

A plugin's `chi.on` handler that **raises** tells you once per hook in a
worker, on the plugins' surface ([plugins.md](plugins.md)). A config hook
(config.yml's own files) keeps its behaviour: no notice, just the log. A UI
that joins later reads the same lines from `Engine#plugin_warning`.

In the [bundle test kit](plugins.md#testing-a-bundle-experimental) a hook that raises raises
`Testing::HookFailed` out of the call that fired it, under every `on_error`.

## Runtime Hook Registration

You can also register hooks programmatically during a turn (they are cleared
automatically after each `run_turn`; one that raises is logged, tells you once
per event in a worker, as a bundle's does, and the next hook runs):

```ruby
engine = Samagotchi::Engine.new
engine.register_hook(:before_turn) do |event|
  puts "Turn starting..."
end
engine.run_turn(session, "Hello")
# Hooks cleared automatically — won't fire on the next turn
```

## Example Plugins

**Logging every tool call:**

```ruby
# ~/.config/samagotchi/hooks/audit.rb
class Audit
  def call(event)
    return unless event[:type] == :after_tool_call
    puts "[audit] #{event[:tool]} → #{event[:output][0..100]}"
  end
end
```

**Tracking tool call counts:**

```ruby
# ~/.config/samagotchi/hooks/tool_counter.rb
class ToolCounter
  def initialize
    @counts = Hash.new(0)
    @mutex = Mutex.new
  end

  def call(event)
    return unless event[:type] == :after_tool_call
    @mutex.synchronize { @counts[event[:tool]] += 1 }
  end

  def report
    @mutex.synchronize { @counts.dup }
  end
end
```

<a id="guardrails-from-a-hook"></a>
**Guardrails from a hook (allow / ask / deny):**

```ruby
# ~/.config/samagotchi/hooks/safety.rb
class Safety
  def call(event)
    return unless event[:type] == :before_tool_call
    command = event[:targets][:command].to_s   # execute / task_create
    if command.include?("rm -rf /")
      event[:guardrail].deny!("dangerous command denied by policy")
    elsif event[:targets][:outside_repo]
      event[:guardrail].ask!("writes outside the repo", scopes: %w[once session])
    end
  end
end
```

`event[:guardrail]` is the call's verdict. `deny!(reason, rule: nil, source: nil, advice: nil)`
and `ask!(reason, scopes: nil, rule: nil, source: nil)` vote; the strictest
vote wins (deny > ask > allow) and a vote never relaxes it, so a later hook
can't undo a deny. An ask goes to the user (see [Guardrails](guardrails.md#ask)).
`advice:` replaces the fixed "Do not retry it…" tail of the deny text with
the voter's own (a guard that wants the model to retry a corrected call:
`Retry with "…".`).

`event[:context]` is `{cwd:, repo_root:, branch:, session_id:, interface:, origin:}`
(`interface` is `:worker` or `:non_interactive`). `event[:targets]` is
what the call acts on, resolved as the tools resolve it:
`{command:, paths:, cwd:, repo_root:, outside_repo:, git_dirs:}`. `outside_repo`
is measured from the session's repo, not the call's `cwd:`; `git_dirs` lists where
a shell call runs git that changes a checkout (`"unknown"` for a folder the
text doesn't tell; `[]` for other tools).

The older flag still works: `event[:blocked] = true` with an optional
`event[:block_reason]`. It is folded into the verdict after each hook (so it
is sticky too), and the model gets `[<tool>] Error: blocked by guardrail: <reason>`
(default reason `blocked by hook`). A verdict's deny reads
`[<tool>] Error: denied by guardrail (<rule or hook>): <reason>. … Do not retry it …`
(after a user's Deny on an ask: `[<tool>] Error: The user declined this call… It needed approval (<rule or hook>): <reason>. …`).
Either way the activity status is `blocked`, and `:after_tool_call` still fires,
with `status: "blocked"`.
Only `:before_tool_call` votes.

**Mutating params (legacy):**

```ruby
# ~/.config/samagotchi/hooks/safety_legacy.rb
class SafetyLegacy
  def call(event)
    return unless event[:type] == :before_tool_call
    tool = event[:call][:name]
    if tool == "execute" && event[:call][:content]&.include?("rm -rf /")
      event[:call][:content] = "echo 'Safety check: dangerous command blocked'"
    end
  end
end
```

Note: `:before_tool_call` can replace the `:call` hash to change what runs; `tool_call_started` (what the UIs show) and the rules see the final call.

### The call a hook sees

`event[:call]` is the same hash for every model format (Gemma, Qwen, the
chat path): `name:`, `content:`, `path:`, `scope:`, plus the tool's other
parameters by their own names (symbol keys). `content:` holds the tool's
main argument (`""` when it has none), `path:` the parameter named in its
column, and an argument the model left out is `nil`. Text values are
stripped of surrounding whitespace, except file text, an edit's
`old_text`/`new_text`, `env` and `options`.

| Tool | `content:` from | `path:` from | Own fields |
|------|-----------------|--------------|------------|
| `execute` | `command` | — | `description`, `cwd` |
| `read` | `path` | — | `start_line`, `end_line` |
| `write` | — | `path` | `content` |
| `edit` | — | `path` | `old_text`, `new_text`, `start_line`, `end_line` |
| `memory_read` | `name` | — | `scope` |
| `memory_write` | — | `name` | `content`, `scope`, `description`, `current_model_only`, `remove` |
| `task_create` | `command` | — | `cwd`, `env` |
| `task_get` | `id` or `task_id` | — | — |
| `task_list` | — | — | — |
| `task_stop` | `id` or `task_id` | — | — |
| `task_wait` | `id` or `task_id` | — | `timeout`, `tail_lines`, `done_pattern` |
| `web_fetch` | `url` | — | — |
| `register_reminder` | `name` | — | `description`, `interval_minutes` |
| `cancel_reminder` | `name` | — | — |
| `list_reminders` | — | — | — |
| `schedule_task` | `prompt` | — | `title`, `every`, `weekday`, `time`, `date`, `mode`, `keep_links` |
| `list_schedules` | — | — | `include_disabled`, `all` |
| `cancel_schedule` | `name` | — | `all` |
| `list_sessions` | — | — | `cwd` |
| `list_projects` | — | — | — |
| `project_memory` | `name` | — | `project` |
| `send_note` | `text` | — | `session` |
| `ask_session` | `question` | — | `session`, `token` |
| `forward` | — | — | `session`, `project`, `message`, `note`, `start` |
| `context_read` | `name` | — | `offset`, `limit` |
| `delegate` | `task` | — | `model`, `session`, `cwd`, `toolkit`, `bundles`, `wait`, `timeout` |
| `delegate_result` | — | — | `session`, `timeout` |
| `ask_user_question` | `question` | — | `question`, `options`, `header`, `multi_select`, `allow_freeform` |
| `objectives` | `note` | — | `action`, `id`, `note`, `evidence`, `state`, `change`, `text` |
| `plugin_reload` | `bundle` | — | `from`, `back`, `to`, `out` |
| `forget_outputs` | `note` | — | `ids`, `note`, `keep`, `restore`, `steps`, `list`, `dry_run` |

A `write`'s `content:` is the file text; an `edit` carries `old_text:` and
`new_text:` (its `content:` is `""`). A plugin or MCP tool's call has its
arguments whole on `args:` (string keys) instead, and its `content:` is those
arguments as JSON. `call[:called_as]`, when there, is the name the model called the tool by: an alias's (`bash`
for an `execute`), or `"call_tool"` for a forwarded call of a declared tool (below). An MCP tool's call is chi's `call_tool` (its tool index's, which the mcp
bundle runs): `tool: "call_tool"`, with `args: {"tool" => "<server>/<tool>", "args" => {…}}`.
A built-in or plugin tool reached through `call_tool` (`chi/delegate`, `chi/claude_send`: a tool the
session's toolkit doesn't declare) fires as that tool, its call built as a direct call's, with
`call[:via] == "call_tool"`.
A tool the session declares reached through `call_tool` (`call_tool(tool: "read")`, `chi/read`, a
layer's `forget_outputs`) fires as a direct call of it, with no `via:` (one identity per tool), and
`call[:called_as] == "call_tool"`; with `tools.call_tool_declared: reject` it is refused instead
("read is declared …; call it directly"), with no hook ([configuration.md](configuration.md#toolkits)).
A hook that drops `via:` or rewrites the call to a tool the toolkit removes gets the call refused
by its name.
On a Messages host (`api: anthropic`), the model may call those tools by their own names (they
go out deferred, [configuration.md](configuration.md#toolkits)): a direct `delegate` fires as a
declared tool's call, with no `via:`; a direct `mcp_fs_read` fires as the `call_tool` call it
stands for (`tool: "call_tool"`, `args: {"tool" => "fs/read", "args" => {…}}`), as if the model
had called `call_tool`.

## Bundle hooks

A bundle hooks events from its `plugin.rb` with `chi.on` (next to its
commands and tools): see [Plugins](plugins.md). There `ctx.notify`,
`ctx.steer` and the other `ctx` helpers act as this page's `event[:notify]`…
do for the event the block runs for, and `chi.on(:before_tool_call,
on_error: :fail_closed)` makes a guard that fails closed.

- Ordering: bundle hooks fire by `(priority, bundle_name, hook_name)` (lower priority first), then plain `config.yml` hooks in registration order. Bundle hooks are process-scoped: they survive the per-turn `clear_hooks` (only plain hooks are cleared).
- Settings: the plugin's class gets the bundle's section of `config.yml` `bundles:` (see [Settings](#settings)).
- A bundle can also ship YAML rules in `guardrails/*.yml`; see [Guardrails](guardrails.md#the-guardrails-bundle).
- Shipped bundles (in a profile, `core` or `dev`, or in no profile and installed by name; see [Bundle profiles](memory.md#bundle-profiles-core-and-dev)): `chi bundle install guardrails` (rules, see [Guardrails](guardrails.md#the-guardrails-bundle)) and `chi bundle install known-names` (a plugin's `before_tool_call` hook, see [Guardrails](guardrails.md#the-known-names-bundle)), `chi bundle install source-links` (a plugin's `after_turn` and `question_asked` hook: links source refs, see [The source-links bundle](#the-source-links-bundle)), `chi bundle install btw` (a plugin: `/btw`, see [Bundles](bundles.md#the-btw-bundle)), `chi bundle install mcp` (a plugin: tools from MCP servers, see [Bundles](bundles.md#the-mcp-bundle)) `chi bundle install loop-guard` (a plugin: breaks tool-call loops, see [Bundles](bundles.md#the-loop-guard-bundle)), `chi bundle install check-in` (a plugin: checks on a long turn, see [Bundles](bundles.md#the-check-in-bundle)), `chi bundle install slow-commands` (a plugin: commands that ran past the execute limit are run as tasks next time, see [Bundles](bundles.md#the-slow-commands-bundle)), `chi bundle install agents-md` (a plugin: a nested AGENTS.md is steered into the conversation on the first touch under its directory, see [Bundles](bundles.md#the-agents-md-bundle)), `chi bundle install cost-cap` (a plugin: a per-session $ cap, `/cap`, see [Bundles](bundles.md#the-cost-cap-bundle)), `chi bundle install work-cap` (a plugin: a per-session cap on tool calls and active minutes, `/workcap`, see [Bundles](bundles.md#the-work-cap-bundle)), `chi bundle install ruby` (a plugin: an RSpec run with no examples at all, a hint, see [Bundles](bundles.md#the-ruby-bundle)) `chi bundle install skills` (a plugin: `/skill`, versions of skills, see [Bundles](bundles.md#the-skills-bundle)), `chi bundle install github-pr` (attached context: the branch's open PR, see [Bundles](bundles.md#the-github-pr-bundle)), `chi bundle install coordinator` (a plugin: parallel work in worktrees and child sessions, see [Bundles](bundles.md#the-coordinator-bundle)), `chi bundle install claude-peer` / `codex-peer` (a plugin: talk to a Claude Code or Codex session, see [Bundles](bundles.md#the-claude-peer-bundle)), `chi bundle install model-notes` (memories: reviewed model notes, see [Bundles](bundles.md#the-model-notes-bundle)), `chi bundle install decision-card` (a plugin: a long answer's question as a card, see [Bundles](bundles.md#the-decision-card-bundle)), `chi bundle install inline-widgets` (a plugin: prompt sections that teach the `chi-ui` blocks chi web draws, see [Bundles](bundles.md#the-inline-widgets-bundle)) and `chi bundle install web-search` (a plugin: a `web_search` tool through your SearXNG, in no profile, see [Bundles](bundles.md#the-web-search-bundle)).
- Installing a bundle runs its plugin at `Engine` startup. Only install bundles you trust, as you would a gem.

### Class-file hooks are retired

Bundles used to ship hooks as class files: `hooks/*.rb` with a `hooks:` map in
`manifest.yml` (`event:`, `on_error:`, `priority:`, `sha256:`). chi no longer
installs or loads them:

- Installing or upgrading a source that has a `hooks:` entry or a `hooks/*.rb`
  file is refused (`hooks: class-file bundle hooks are retired: …`), its
  `--dry-run` too; `chi bundle check` reports it as `hooks-retired`. An empty
  `hooks: {}` is fine.
- A bundle an older chi installed with hooks keeps its memories, rules, plugin
  and scripts. Its hooks don't load, and nothing says so any more (chi 0.158 to
  0.166 announced them at the first turn, in `chi bundle status` and in
  `chi update`): reinstall or upgrade the bundle to clear them.
- The next install or upgrade from a source without hooks removes the old
  `hooks/` (an edited hook, or a file the record doesn't know, is copied to
  the trash first; a dev link never): `Removed (chi no longer loads
  class-file bundle hooks): hooks/x.rb`, and the dry run and `chi update`'s
  plan say so. `chi bundle uninstall` still removes them the same way.
- To port one, move the class's `#call` into a `chi.on(event)` block of the
  bundle's `plugin.rb` (one block per event; `on_error: :fail_closed` for a
  fail_closed guard, with `plugin: required: true` in the manifest), then drop
  `hooks/` and `hooks:`. known-names 0.2.0, source-links 0.7.0 and chi-nah 0.2.0
  are ported examples.

## The source-links bundle

```sh
chi bundle install source-links    # or chi bundle install dev
```

installs a plugin with one hook on `after_turn` and `question_asked` (`chi.on`, priority 90) and a short memory. It
lives in its own repo, which has its settings and issues:
[chi-source-links](https://github.com/dm1try/chi-source-links#readme). chi ships a copy of one tagged version, so
install it by name, not from the repo's address: `chi update` then keeps it current.

When the model's answer
mentions a known source ref — a JIRA ticket, a GitHub issue, an internal
wiki page — the web links it in the answer (below), and every UI shows one
line right after the message:

```
sources: JIRA JIRA-123 → https://myjira.com/browse/JIRA-123, JIRA JIRA-10 → https://myjira.com/browse/JIRA-10
```

The note is **not part of the conversation**: it is an event shown to the
user, never stored in the session file. A UI replays it with the session's
cards (a page reload keeps it, after the worker stopped too). Only the
model's final answer is scanned (the last `role: "model"` message), and only
the first 20 000 characters of it. A ref that is already a link is skipped —
inside a bare URL (`https://x.com/JIRA-123`), in a markdown link's target, or
in a markdown link's label when the target names the same ref
(`[JIRA-123](https://x.com/JIRA-123)`) — while `see https://x.com JIRA-123`
and `[fix for JIRA-123](https://github.com/o/r/pull/9)` still link. A ref
glued to URL punctuation (`/browse/JIRA-1`, `?key=JIRA-1`, `JIRA-1/foo`) is
skipped too; `Ticket:JIRA-5` and `#JIRA-123` are ordinary plain text and do
link. The line names each URL once (compared case-insensitively: `#12` and
`dm1try/samagotchi#12` may be one issue, and with `case_insensitive: true`
`JIRA-1` and `jira-1` are one ticket), in first-occurrence order, whatever
order the sources are configured in. With no sources configured the hook is a
silent no-op.

**In the web** the refs are also links in the answer itself: each
occurrence becomes `[JIRA-123](https://myjira.com/browse/JIRA-123)` through
[`event[:present]`](#presenting-the-answer-display-only), so the model's
text stays as it was, and the links survive a reload and a stopped worker
(they are the answer's `display` in the session file). The same skip rules
apply, and a ref in code (a `` `span` `` or a fenced block) or anywhere in a
markdown link is left as it is; past the first 20 000 characters the answer
is unchanged. The terminals see only the line; `note: false` drops it and
keeps the web links. With markdown on, the web leaves the line out when the
answer links every URL it names, since it would only repeat them as plain
text ([`fallback_for: :display`](#what-a-hook-can-do-the-runtime)); it shows
when it names one the answer doesn't link (a ref only in code, two sources on
one ref) and whenever markdown is off (its URLs are links in the web). Bundle
0.4.0 needs chi 0.35.0 for that.

Each ref the answer links is also a [ref on the
answer](#refs-on-the-answer-display-only): kind `issue` (or the source's
`kind:`, a short lowercase word other than `file`), target `{id: "JIRA-123"}`,
label `JIRA JIRA-123`, and one action, **Open in JIRA** (the source's name),
its URL. The web's ref menu on the link shows it. A ref whose URL isn't
http(s) stays a markdown link only. Bundle 0.5.0 needs chi 0.61.0 for that.

The `prefix:` form compiles to `\b<prefix>-(\d+)\b` and the URL is
`base_url` + the full ref text (`JIRA-123`). The `pattern:` form takes a
regex and a `url:` template with placeholders (below). `case_insensitive:
true` adds the `/i` flag. Past `max` refs the line ends with `… +N more`.

Each regex is compiled with a per-regex timeout (0.5 s, per match attempt),
so a catastrophic pattern is abandoned instead of hanging the turn: that
source is skipped whole (its partial matches are discarded) with a warning,
and the others still report. An entry with neither `prefix:` nor `pattern:`,
or a pattern that does not compile, is skipped with a warning at load. The
hook is `on_error: log`: a bug in it warns and the turn is unaffected. As with
every plugin, a running worker picks it up after its next start.

### Placeholders, and the project's own repo

A `url:` template (the `pattern:` form only; `base_url:` is always
`base_url` + the ref) can use:

| placeholder | value | when it can't be filled |
|---|---|---|
| `{match}` | the first capture group, else the whole ref | never: it falls back to the ref |
| `{1}` … `{9}` | a numbered capture group | the group didn't take part: the ref is **not linked** |
| `{name}` | a named capture group `(?<name>…)` | the group didn't take part: **not linked** |
| `{repo}`, `{host}` | the named group `repo` / `host` when the pattern has one and it took part; else the project's git remote | neither: **not linked** |

A ref with a placeholder that can't be filled is left out of both the line
and the answer: no URL is built with a hole in it (another source on the same
ref can still link it). A `{word}` or `{N}` that is none of the above (not a
group of the pattern, or `{7}` in a two-group pattern) stays as literal text,
with one warning when the source is loaded. Every value is percent-encoded
(everything outside `A-Za-z0-9-._~`, `/` included), except that `{repo}`
keeps its `/` between segments (GitLab's `group/sub/proj`); a `{repo}` with an
empty, `.` or `..` segment counts as unfilled.

So one source links both `#12` in this project and a cross-repo ref:

```yaml
bundles:
  source-links:
    sources:
      - name: GitHub
        # `#12` → this project's repo; `owner/repo#12` → that repo
        pattern: '(?<![\w/&])(?:(?<repo>[A-Za-z0-9][\w-]*/[\w.-]*\w))?#(?<num>\d+)\b'
        url: 'https://github.com/{repo}/issues/{num}'
        remote_host: github.com
```

```
sources: GitHub #12 → https://github.com/dm1try/samagotchi/issues/12, GitHub rails/rails#5 → https://github.com/rails/rails/issues/5
```

GitHub redirects `/issues/N` to `/pull/N` and back, so one URL covers issues
and pull requests. The lookbehind keeps `&#123;`, `x/#1` and a partial
`b/c#1` inside `a/b/c#1` out; code and URLs are skipped as always. `PR #12`
links, `PR#12` doesn't (a `#` right after a letter). The pattern is loose on
purpose: a bare `#\d+` also matches "step #2", and `and/or#5` or `TCP/IP#3`
read as qualified refs. A stricter variant wants `PR #`, `issue #` or a
qualified ref:

```yaml
        pattern: '(?<![\w/&])(?:(?<repo>[A-Za-z0-9][\w-]*/[\w.-]*\w)#|\b(?:PR|[Ii]ssue) #)(?<num>\d+)\b'
```

**Where `{repo}` and `{host}` come from.** Without a named group that took
part, they come from `git remote get-url <remote>` run in the session's
working directory (the worker's; a `--non-interactive` one-shot's is the
terminal's current directory). `remote:` picks the remote, default `origin` — a fork
sets `remote: upstream`. Git applies `insteadOf` rewrites and includes, and a
worktree reports its main repo's remote. The URL forms understood are
`https://`, `http://`, `ssh://`, `git://` (credentials and port dropped) and
scp-like `[user@]host:owner/repo`; the repo is the path without a trailing
`.git` or `/`. A local path, `file://`, no git, no repo or no such remote
leaves the ref unlinked, silently (a debug log line only). Git is asked only
when a hit needs it — a JIRA source or a qualified ref never runs it — and
the answer, even "none", is remembered for the worker's life: a remote
changed mid-session counts after the worker's next start.

`remote_host:` (a host or a list, compared case-insensitively) applies the
remote-derived links only when the remote's host is one of them, so a
`https://github.com/{repo}/…` template never points a GitLab project's `#12`
at github.com. A qualified ref is linked whatever the local remote is. An SSH
alias (`git@github-work:o/r.git` from a multi-account `~/.ssh/config`) or an
`insteadOf` mirror reports its own host; list it too:
`remote_host: [github.com, github-work]`.

Two Ruby regex notes. With named groups in a pattern, a plain `(…)` doesn't
capture and gets no number, so `{1}` is the first *named* group, and so is
`{match}` (in the example above `{match}` is the repo part): use either named
or numbered groups in one pattern, and named placeholders with named groups.
And a pattern with a `host` (or `repo`) group lets the model's text choose the
link's domain (or repo): the escaping rules out URL injection, but the choice
of the target is the model's.

