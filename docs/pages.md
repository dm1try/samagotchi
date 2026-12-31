# Pages: scripts that say what to show

A page is a Ruby script that gets its data any way a script can (another program's `--format json`, a file, the
session files) and hands rows and text to `ui`. `chi page run NAME` runs it and stores what it built; what shows a
page draws from that stored result, so showing it runs nothing. Pages run from the terminal and show in chi web, where
Refresh runs them again ([In chi web](#in-chi-web)).

**A page is code you trust.** It runs as you, with your files and your network, like any Ruby script chi writes for
you. There is no sandbox.

## Asking chi for a page

Say what you want to see and that you want it kept: "make me a page of …", "I'd like to reopen this in the web: …",
"keep this as a page". chi follows its shipped pages skill (`skill_pages`, [docs/memory.md](memory.md#skills)): it
finds the pages folder with `chi self`, writes `NAME.rb` there, runs `chi page run NAME`, compares the stored rows
with where they came from, fixes what failed, and answers in a line or two with the link `[Title](#/p/NAME)` (with
Markdown off, the link is plain text: the page is under the `pages` pill in chi web's top bar). "Change the page …" edits the script
and runs it again; "remove the page …" is `chi page rm NAME`.

- It uses `chi page list`, the read tool, `chi page run` and `chi page rm`, never a shell command that names the pages
  folder (those ask you, and a turn nobody watches stops there).
- **Strict mode** (`guardrails.mode: strict`): writing the script asks (`write-outside-repo`: you, or whoever may
  answer for the session, such as a parent agent or System 1); if it is denied, chi says so and stops.
- A participant's turn ([chi share](cli.md)) can't write chi's config folder or run chi commands: a page asked for
  there is refused.

## A page

```ruby
# ~/.config/samagotchi/pages/usage.rb
page "Usage, last 7 days" do |ui|
  data = JSON.parse(`chi-usage --days 7 --format json`)
  ui.text "Stored cost per model. #{data["totals"]["turns"]} turns."
  ui.table data["groups"].map { |model, g| g.merge("model" => model) },
           columns: { "model" => "Model", "turns" => "Turns", "cost" => "Stored" },
           format: { "cost" => :money }, key: %w[turns cost],
           total: { "model" => "Total", "turns" => data["totals"]["turns"], "cost" => data["totals"]["cost"] }
end
```

```
$ chi page run usage
page usage: "Usage, last 7 days" (0.4 s)
- text: Stored cost per model. 412 turns.
- table, 3 rows, columns: Model, Turns, Stored
    claude:sonnet-5-5 | 96 | $14.2210
    openrouter:deepseek-v4 | 141 | $3.9042
    splash:qwen3.8-flash-next | 175 | $0.0000
    total: Total | 412 | $18.1252
```

The file is `NAME.rb` under `~/.config/samagotchi/pages/` (`$XDG_CONFIG_HOME/samagotchi/pages/`). A name is lowercase
letters, digits and hyphens, a letter or a digit first, at most 40. `json` is loaded; `require` anything else you use.

## What `ui` takes

A script calls `page "Title" do |ui| … end` once: a second call, or none, fails the run. The blocks show in the order
the script adds them, at most 20.

- **`ui.text(markdown)`**: a text block, Markdown. At most 16 KB.
- **`ui.table(rows, columns:, format: {}, key: nil, total: nil)`**: a table.
  - `rows`: a list of Hashes (string or symbol keys). At most 500 are kept; the rest are dropped and the page says how
    many.
  - `columns:` (required) a Hash `key => label` in the order to show, or a list of keys (the label is the key). At most
    12.
  - `format:` `key => :money` (`$14.2210`), `:count` (`1.2k`, `3.4M`) or `:session` (below). Nothing else: format
    other columns as text yourself. A number rounds halves up (`1250` is `1.3k`), the same in the terminal and in chi
    web. The stored cell stays the number, so the column still sorts as numbers.
  - `:session`: the cell is a **full** session id (36 characters). It shows as its first 8 characters, and in chi web
    a click opens that session. Any other cell in the column, a short id too, shows as its text with no link.
    `chi page run --format json` has the full id.
  - `key:` the columns a phone shows before a row is opened, besides the first column, which always shows. Without it:
    the first two columns whose cells are all numbers or empty.
  - `total:` a Hash by column key, shown as a last row.
  - A cell: a number stays a number, `nil` shows blank (`—` in the terminal), `true`/`false` stay, anything else is
    its text (NaN and Infinity too). A whole number of any size keeps all its digits, in chi web too (a post's or a
    message's long id); a browser older than Safari 18.4 or Chrome 114 rounds one over 2^53. A cell over 300 characters is cut with `…`.
- **`ui.walk(title:, actors:, steps:)`** (or one Hash): a scenario walk, the same data and rules as a `chi-ui` walk in
  an answer ([inline widgets](internals/inline-widgets.md#the-schemas)), drawn by the same widget. A walk the schema
  refuses fails the run with its reason.

A rule broken fails the run with a message naming the block and the limit: `table 2: column "cost" has format
:percent (use :money, :count or :session)`, `table 1 has 13 columns (at most 12)`.

## Parameters: choices on the page

From the chi after 0.200.0 a script may declare **parameters**: a fixed list of choices the page shows as buttons
under its title. A tap runs the script with that choice.

```ruby
days = param "days", { "7" => "7 days", "14" => "14 days", "30" => "30 days" }, label: "Period"

page "Usage" do |ui|
  data = JSON.parse(`chi-usage --days #{days} --format json`)
  ...
end
```

- **`param(name, choices, label: nil)`** returns this run's value, always text (`days.to_i` for a number). It is a
  word of its own, like `page` and `runtime`, not a `ui` call, and may be called anywhere in the script: before,
  inside or after the `page` block (the title may use it).
- `name`: lowercase letters, digits and underscores, a letter first, at most 24 characters.
- `choices`: a Hash `value => label` in the order to show, or a list of values (the label is the value), as `columns:`
  of `ui.table` reads. 1 to 6 choices, each value unique, each value and label 1 to 24 characters. One choice is
  allowed (a list built from data may have only one).
- **The default is the first choice.** There is no `default:`: order the list.
- `label:` what the page shows before the choices, at most 24 characters; without it, the name.
- At most 3 params a page; the same name twice fails the run.
- A broken rule fails the run with a message naming the param: `param days has 7 choices (at most 6)`.
- Choices built from data work: `param "project", projects.first(6)` is fine within the limits.

**Only a value from the script's own list ever reaches the script**, from the terminal and from the page alike. They
differ in what happens to one that isn't there:

- **The terminal is strict.** `chi page run usage days=90` fails with `param days is "90" (use 7, 14 or 30)`, and a
  name the script never declared with `the script has no param "dayz" (it has: days)` (or `the script takes no
  params`). The last good result is kept.
- **The page falls back.** chi web can only ask for what an earlier run stored, and the script (or the data its
  choices come from) may have changed since: a choice that is gone takes the default, and the run goes on. A toast
  says what ran instead: `Ran Period: 7 days: 90 days is no longer a choice`.

There is **one stored result per page**, as without params: it records the values that made it, and the page presses
those. A run with no value takes the default, not the last choice: `chi page run usage` puts the page back on 7 days.
Refresh keeps the choice *this page* shows; two tabs, or a terminal run, may each run it with another, and the last
run wins.

## Reading chi's data: `runtime`

From chi 0.189.0 a script has **`runtime`** next to `page`: what chi itself knows, read in the page's own process
from this chi's code (no `chi` on `PATH`, no second boot, nothing changed). A page that never calls it loads none of
it. On an older chi `runtime` is a `NameError`, and the run fails with it (the last good result kept).

- **`runtime.schedules`**: every durable schedule ([scheduling.md](scheduling.md)), the earliest due first. Each has
  the keys `chi schedule list --all --format json` gives a schedule as methods: `id`, `name` (its title, or the start
  of its prompt in quotes), `title`, `mode`, `prompt`, `recurrence_words`, `next_due`, `last_fired`, `last_result`,
  `enabled`, `state` (`on`, `firing` or `off`), `off_reason` (`owner`, `skips`, `failures`, `done`, `missed` or
  `off`; nil unless off), `skips`, `max_skips`, `failures`, `max_failures`, `skip_window`, `anchor`, `head`,
  `created_at`, `history`: its runs, oldest first, each with `at`, `status`, `detail`, `session_id` and `code` (the
  reason as a code, nil where none is known: classify by it, never by `detail`'s words), and
  `condition`: its `--if CMD` as `{"cmd", "by", "set_at"}`, nil for none ([Conditions](scheduling.md#conditions---if)).
  Times are ISO 8601 UTC strings, nil when there is none.
  - `runtime.schedules.rows`: every schedule as a table row (all but `history`): `ui.table runtime.schedules.rows,
    columns: { "name" => "Name", "state" => "State" }`.
  - `.warning`: `chi schedule list`'s warning when nothing ticks the schedules, else nil; `.unreadable_ids`: the id of
    each entry of `schedules.json` that doesn't read (nil for one with no id).
  - A `schedules.json` that isn't JSON fails the run with the store's own words (`… is not readable JSON …: fix or
    remove it before changing schedules`). The read takes no lock and writes nothing, though chi's debug log may get a
    line for an entry that doesn't read.

- **`runtime.sessions(project: nil, days: 14)`** (from chi 0.195.0, `days:` from 0.222.0): one project's sessions, or every project's, over the
  last days, as counts (a `SessionStats::Listing`). Read-only and local: it reads the session files, `analytics.json`
  and `cards.json`, takes no lock and starts no worker.
  - **How far back.** `days:` is a whole number from 1 to 366; anything else fails the run. It is capped by
    `session.retention_days` (14 by default, so a default install gives 14 whatever is asked; 0 caps nothing):
    `days` on the listing is the number really read, so print that one.
  - **Which project.** `project: :all` reads every project's sessions and the ones in none: what a question about
    models needs, since one project's would leave the others out without a word. Otherwise `project:` is a folder:
    its project is read (a worktree gives its repository, a `chi project init` folder its marked folder), even with no
    session in the window (then `session_count` 0 and no sessions). nil, or a folder in no project: the project of
    the newest session **you started** (not a delegate, and started by no agent, schedule or participant; a web tab's,
    a TUI's, `chi send`'s and a continued link's count as yours), else the newest session's. `runtime.sessions(project: runtime.launch_dir)` reads the project
    `chi page run` was typed in.
  - **The listing.** `project` (`name`, `path` with `~` for your home, `session_count`; nil only when no project is
    picked: `:all`, or no `project:` folder in a project and no session in the window), `picked_by` (`"folder"`,
    `"newest"` or `"all"`), `projects` (every other project in the window, for `:all` every one, most sessions first),
    `sessions` (newest updated first), `days`, `since` (the window's start, ISO 8601 UTC), `sessions_capped` (true when
    more than 2,000 sessions matched: the cap counts after the project filter, and is lower when `session.max_count`
    is, 500 by default), `unreadable` (files that didn't read; their counts are 0). `test_run` and
    `scratch` sessions are left out; archived ones and delegates count.
  - **A session** (`SessionCounts`): `id`, `created_at`, `updated_at`, `model_name`, `delegate`, `chain_link`,
    `turns`, `tool_calls_by_tool` and `tool_errors_by_tool` (tool → n), `blocked` (every guardrail deny: a rule, a
    hook, you or a parent declining, a tool not in the toolkit), `auto_allowed` (System 1's), `mid_turn_lines` (your
    own lines into a running turn), `steers_by_source` (plugins' steers), `approvals_by_rule` (rule →
    `{"asked", "once", "wide", "denied", "unanswered", "by_parent"}`; a question with no rule under `(no rule)`),
    `cards_at_cap` and `hook_notices_by_bundle` / `notices_at_cap` (see "at least" below), `context_window`,
    `side_cost` (recaps, `/btw`, `ask_model`: a session total, not windowed), `schedule_id` (the schedule whose
    chain link it is, else nil), `project` (its project's name, nil for none), `parent_id` (the session a delegate
    works for, or a fork came from) and `continues` (the chain link before it): ids, nil for none. With the last two a
    page can add up a session and its delegates, or a chain; a link outside the days or past the cap isn't in the
    listing, so it is missing from such a sum.
  - **A turn** (`TurnCounts`): `id`, `started_at`, `status` (`completed`, `failed`, `canceled`), `cancel` (`you`: your
    Stop or Ctrl-C, a participant's cancel included; `hook`; `interrupted`: the worker went mid-turn, never a
    cancel; `other`; nil when not cancelled), `cancel_bundle` (the hook's bundle), `automatic` (started by no
    person: a schedule, a delegate report, a reminder), `model` (for a failed turn, its model ref without the host),
    `cost` (reported plus estimated), `tool_calls`, `tool_errors`, `tool_calls_by_tool`, `tool_errors_by_tool`,
    `failure_kind` (one of `host_model_not_found`, `host_rejected`, `host_error`, `timeout`, `host_unreachable`,
    `context_overflow`, `empty_answer`, `other`, `none`; nil unless failed: by the turn's error kind where that names
    one, else by its failure line) and `context_used_tokens`.
  - **A turn's own numbers**, under its record's names; nil when the record has none, never 0 or a default:
    `duration_ms`, `gen_ms` (the model's time), `generations` (requests), `retries`, `prompt_tokens_sum` and
    `cached_tokens_sum` (over the turn's requests, the cached part inside the prompt's), `reprefill_tokens_sum`
    (tokens the server had to read again; nil: none, or not recorded), `completion_tokens` and `reasoning_tokens`
    (sums), `decode_ms` and `decode_tokens` (a group's speed is its summed `decode_tokens` over its summed `decode_ms`,
    not the mean of the turns' speeds).
  - **What a turn ran with** (from the chi after 0.221.0; nil for an older turn, which means unknown):
    `chi_version`, `thinking` (chi's setting: the host may have been sent another effort, or have ignored it),
    `llm_context` (`none`, or the layers: `stale|forget`) and `toolkit` (`lean +web_fetch`)
    ([sessions.md](sessions.md)).
  - **A turn's tool time**: `tool_ms` is its calls' durations added up. A question to you (`ask_user_question`) is
    tool time; a command handed over to a background task counts until the hand-over. `waited_ms` is the time its
    calls waited on an approval, System 1's judging included, and isn't in `tool_ms`. It is approximate: 1-5 ms of
    rounding a call, and a call cut while its card was open has its wait in `tool_ms`.
  - **The window.** Turns count by when they started; tool records, approvals and notices by their turn; your lines
    and steers by their own time; a question with no turn id by when it was asked. Anything with neither is left out.
  - **No text.** Counts, ids, times, model names, chi versions, setting words, the project's name and path,
    and the names the Hashes are keyed by (tools, rules, bundles, steer sources): never a message, a title, a tool's
    output or command, or a failure's words (only its kind).
  - **"At least".** `cards.json` keeps the last 20 questions and cards, and the last 20 notices: `cards_at_cap` /
    `notices_at_cap` say a session's approvals / hook notices may be more. An approval a participant's turn asked
    counts with yours.
  - A running turn reads as its last save: missing, or `interrupted` after a checkpoint.
- **`runtime.launch_dir`** (from chi 0.195.0): the folder `chi page run` was typed in, an absolute path; nil when chi web's Refresh ran
  the page, or when the folder is gone. The run itself still happens in the pages folder
  ([Where a run happens](#where-a-run-happens)).
- **`runtime.settings`** (from chi 0.195.0): a bundle page's own settings: the keys its manifest lists in `settings:`, from config.yml
  `bundles: <bundle>:`, as written (the page checks their types). `{}` for your own page, for a bundle with no
  `settings:`, and when config.yml has none.
- **`runtime.data_dir`** (from chi 0.199.0): a bundle page's own plugin data folder, the one its plugin writes as `ctx.data_dir`
  (`$XDG_STATE_HOME/samagotchi/plugins/<bundle>/`, the same rule: `Paths.plugin_data_dir`), absolute and not
  realpath'd. Read it only: the runtime never creates it, so it may not exist yet (say so on the page). nil for your
  own page: nil means only "not a bundle's page".

The next four give **text from your sessions** (`guard_blocks` and `turns` only when asked). They are **experimental**: they and
what they return may change in any release. `runtime.turn_excerpts` is from chi 0.195.0, `runtime.follow_ups` from
0.223.0, `runtime.guard_blocks` from 0.226.0 and `runtime.turns` from the chi after 0.226.0. When a page that got such
text fails, only the kind of the error and its line are saved and shown: an error's words may quote the text.

- **`runtime.turn_excerpts(turns, include_text: false)`**: for each `[session_id, turn_id]` (worst first, as
  `runtime.sessions` gives them), the turn's failing tool calls with their error results: **text from your
  sessions**, which reaches whatever reads the page. A `TurnExcerpts::Result`: `excerpts`, `left_out` (calls the cap
  dropped), `unpaired`, `unreadable`. An excerpt has `session_id`, `turn_id`, `started_at`, `status`, `failure` (a
  failed turn's line), `calls` (at most 8: `tool`, `target` for a `call_tool`'s `<server>/<tool>`, `status` `error`
  or `blocked`, `args` cut at 200 characters, `result` cut at 300), `paired`, and `prompt` / `answer` (the turn's
  opening message and last answer, cut at 300; nil unless `include_text: true`; a participant's turn has neither, and no `calls`). Every field has key shapes
  redacted and your home as `~`, and all of them together stay within about 4k tokens (14,000 characters), filled
  in the order given. A turn whose calls can't be matched to its messages exactly (a continue turn, a raw-prompt
  batch) is `paired: false`: its calls with tool and status only, never a guess.
- **`runtime.follow_ups(project: nil, days: 7)`** (**going away** after the next release; use `runtime.turns` with
  `include_text: true`: a turn's `message`, and the `answer` of the turn before it): what you wrote after an answer: for each turn you opened in the
  window, the end of the answer before it and the start of your message. **Text from your sessions**, which reaches
  whatever reads the page. `project:` as `runtime.sessions` takes it. `days:` counts whole days before today, and
  today is read too, so two runs on one day start at the same midnight. A `FollowUps::Result`:
  - `pairs`, oldest first, each with `session_id`, `project` (its folder, `~` for your home; nil for none), `at`,
    `answer` (its last 650 characters), `message` (its first 450, a quoted block cut at 120) and `via_send` (it came
    through `chi send`, so a script may have sent it). A text keeps its line breaks and says how much was cut; key
    shapes are redacted and control characters taken out before the cut.
  - **Only your own words**: no message of a schedule, a delegate, an agent, another session, a plugin or a
    participant, no steer or line typed into a running turn, no `!` output, no Verify button's text. A turn a fork
    copied counts once. What you hid or masked with `/edits` reads as the model reads it.
  - `left_out`, as counts: `continued` (first messages of a continued session: their answer is in the session
    before), `unanswered` (the turn before left no answer), `card_texts` (texts you typed on a question's card; at
    least, as a session's cards keep only the last 20) and `reflect_sessions` (sessions with a turn that asked for a
    `skill_reflect…` skill, skipped whole).
  - `project`, `picked_by`, `days`, `since`, `sessions_capped`, `unreadable`: as `runtime.sessions` gives them.
- **`runtime.guard_blocks(project: nil, days: 14, include_text: false)`** (**going away** after the next release; use
  `runtime.turns`: the calls whose `outcome` is `blocked`, and the calls around them): the calls a guard (a rule or a hook) blocked in
  the turns that started in the last days, and what the model did next. `project:` and `days:` as `runtime.sessions` takes
  them. Facts, no text, unless `include_text: true`. A `GuardBlocks::Result`:
  - `blocks`, oldest first, each with `session_id`, `at` (when its turn started; nil when nothing says: such a block is
    always in), `guard` (the bundle's name; `your rules` for `config.yml`'s, `chi` for chi's own, `hook` for one without a
    name), `tool` and `next_step`: `same` (the same call again), `changed` (the same tool), `other` (another tool) or
    `ended` (no more calls in the turn).
  - Facts to judge a block by, nil where they don't apply: `repeats` (the turn's earlier calls with the same arguments that
    got a result), `written_between` (a file was written after the last of them: for a read the same file, for `execute`
    any), `word_seen` and `same_letters` (known-names: the blocked word stands in an earlier result; it is the known name
    but for case and punctuation), `task_seconds` (how long the turn's next task ran, to the end of the wait for it:
    what slow-commands asks for instead of the call).
  - `reason`, `call` and `next_call`: nil unless `include_text: true`, then **text from your sessions**, redacted and cut at
    300 characters. Still nil in a participant's turn, and when a message of the block's step or the next one is hidden or
    masked with `/edits`. `reason` leaves out the guard's advice to the model (loop-guard quotes the earlier result there).
  - A call you or a parent agent declined is not in it, nor what a guard asked about, corrected or only warned about. A
    block a fork copied counts once.
  - `unpaired` (blocks whose call couldn't be found, not in `blocks`), `project`, `picked_by`, `days`, `since`,
    `sessions_capped`, `unreadable`: as `runtime.sessions` gives them.
- **`runtime.turns(project: nil, days: 14, include_text: false) { |session| … }`**: your turns and their tool calls over
  the last days, one session at a time, the oldest first. Facts for your page to judge; chi says nothing about what is
  wrong. Keep what you need of a session and let it go, so a big window doesn't fill the memory:

  ```ruby
  slow = []
  runtime.turns(project: :all, days: 30) do |session|
    session.turns.select(&:counted).each { |turn| slow << [session.id, turn.at, turn.calls.size] if turn.calls.size > 50 }
  end
  page "Long turns" do |ui|
    ui.table slow.map { |id, at, calls| { "id" => id, "at" => at, "calls" => calls } },
             columns: { "id" => "Session", "at" => "Started", "calls" => "Calls" }
  end
  ```

  - `project:` as `runtime.sessions` takes it. `days:` counts whole days before today, and today is read too. A session
    updated in the days comes whole, with its older turns: `counted` says which are in the days.
  - **A session**: `id`, `project` and `working_directory` (`~` for your home; nil for none), `continues` (the id of the
    session it goes on from), `card_texts` (how many texts you typed on a question's card in the days; at least; nil when
    they didn't read) and `turns`.
  - **A turn**: `id`, `at` (when it started; nil when nothing says), `by` (`you`, `participant`, `other`; nil for what
    stands before the session's first message), `via_send` (it came through `chi send`), `counted` (it started in the days,
    or at no known time, and is no copy a fork made), `skills` (the system memories' skills its message names) and `calls`.
  - **A call**: `tool`, `step` (the calls of one step share it), `outcome` (`ok`, `error`, `stopped`, `blocked` by a guard,
    `declined` by you or a parent agent, `unanswered`: an approval or a question that nobody answered, `none`: no result
    found), `guard` (named as `guard_blocks` does; nil unless
    blocked), `alike` (the same calls of a session share a number), `counted` (as the turn's, for this call: a fork copies
    a turn, then goes on in it), `started_at` and `ended_at`.
  - **With `include_text: true`** a turn has `message` and `answer` (its last), a call `args` and `result` (a blocked
    call's is the guard's reason, without its advice to the model): **text from your sessions**, whole, with known key
    shapes redacted, your home as `~` and control characters taken out. nil in a participant's turn, for a call whose step
    you hid or masked with `/edits`, and for a message or answer until such an edit is applied; then it reads as the model
    reads it. Printing a session, a turn or a call shows no text, and `to_h` gives the facts only.
  - **Pick first, then read.** A text is cleaned each time you read it, and that is slow for many: choose the turns and
    calls by their facts, read the texts of those, and cut what you show. What you put on the page is in its saved result.
  - It returns the numbers of the read: `unmatched` (results whose call couldn't be found, by outcome: `{"ok" => 2}`),
    and `project`, `picked_by`, `days`, `since`, `sessions_capped`, `unreadable` as `runtime.sessions` gives them.

### What stays

Everything on this page a script calls is **stable** (`page`, `param`, `ui`, `runtime`), and so are the names of what
`runtime.schedules` and `runtime.sessions` return, but for the four experimental reads above. A stable name goes away
only as [plugins.md](plugins.md#stable-for-bundles) says; new names may come. Not promised: the limits (500 rows,
30 seconds), the words a value has (`"failed"`), and what a param's rules refuse.

`chi bundle check` reads the page scripts of a bundle: it warns about a call or a keyword this chi's page API lacks
(`api`), and about one newer than the oldest chi the bundle's `requires_chi:` admits (`requires-chi-floor`). It doesn't
see everything: not the fields of a row inside a block, nor a `ui` or a listing handed to a method. Run the page in the
bundle's own tests for those.

### Pages that read text of your sessions

`chi bundle install NAME` says in one line when a page of the bundle asks chi for text of your sessions:

```
Page guards: this page reads text of your sessions
```

It means that the page's script calls `runtime.turns` or `runtime.guard_blocks` with `include_text:` (anything but
`false`), or `runtime.follow_ups` or `runtime.turn_excerpts`, which always give text. `chi bundle check` says the same as
an `info text` line. `chi bundle upgrade` and `chi update` name only the pages that didn't read text before.

It is a hint: nothing is asked and nothing is blocked. chi reads the script's own calls, so it misses one in another file
of the bundle. And a page is a Ruby program that runs as you: it can open the session files by itself, and then no line
says so. Install only bundles you trust.

## Pages from a bundle

A bundle can ship pages: its manifest's `pages:` names scripts in its `scripts/` ([plugins.md](plugins.md)), each
`NAME.rb` the page `NAME`. The shipped **schedules** bundle is one: `chi bundle install schedules` adds a
**Schedules** page ([scheduling.md](scheduling.md#the-schedules-page)). The **reflect** bundle adds a **Reflect** page, a **Corrections** page
and the **knowledge** bundle a **Knowledge** page ([bundles.md](bundles.md#the-knowledge-bundle)).

- A bundle's page is listed and runs as yours does (`chi page list` says `schedules bundle`; its JSON carries
  `bundle` and `script`, the path of the script it runs). It shows in chi web after the next list read (a reload, or
  opening the Pages list): an install isn't watched.
- **Your own `NAME.rb` replaces it**: with `~/.config/samagotchi/pages/schedules.rb` there, that script runs. That is
  how a bundle's page is made your own: copy its script (`script` in `chi page list --format json`) there and change
  it. Removing your copy brings the bundle's page back, as never ran.
- **It can't be removed**: `chi page rm schedules` exits 1 with `page schedules comes with the schedules bundle:
  uninstall the bundle or write your own ~/.config/samagotchi/pages/schedules.rb`, and chi web has no Delete for it.
  Uninstalling the bundle takes the page away (its stored result stays on disk, unused).
- A bundle's page lasts as its installed `manifest.yml` does: one edited since lists no page (chi's debug log says
  `bundle_pages_unread`; `chi bundle status NAME` says the file is edited): reinstall the bundle.
- **`no page NAME` says more when a bundle has the page** and chi can't use it, in the terminal and in chi web: the
  bundle needs a newer chi (and how to update this one), isn't installed (`chi bundle install NAME`), is installed in
  an older version without the page (`chi bundle upgrade NAME`), or its installed manifest can't be used
  (`chi bundle status NAME` says why).
- A bundle's script runs only as installed: one edited since (or missing) runs nothing, and the run fails with
  `bundle schedules's scripts/schedules.rb differs from the installed one (reinstall the bundle)`. The same goes for
  every other `.rb` in the bundle's `scripts/`, since the page may load it.
- When a chi upgrade changes a bundle's script, the page says "The script changed" until a Refresh.
- Testing one: `Samagotchi::Testing::Pages.run`, in the bundle test kit
  ([plugins.md](plugins.md#testing-a-bundle-experimental)).

## Running

- `chi page run NAME` runs the script in a Ruby process of its own and prints a summary of each block: a text's first
  lines, a table's labels, first rows and total, a walk's step count. `--format json` prints the stored page.
  `--format lines` prints the stored page in full, uncut: the name and title, `ran_at:` (and `error:` after a failed
  run, which exits 1 as json does, followed by the last lines of the script's stderr, indented), then `== block N:
  TYPE` before each block, a text's lines as they are, a table's labels and one row a line (cells formatted as in the
  summary, `|` between, a newline in a cell as a space) and its total, a walk's title, an `actors:` line and one step a
  line (`s1 | user | does: presses Save | next: end`: the id, the actor, then each field it has by name). In a cell a
  `\` prints as `\\` and a `|` as `\|` (`grep x | head` is `grep x \| head`), so a cell never reads as two; a block's
  line that starts with `== block ` gets a `\` before it, so no block forges another's header. It is the form a model
  reads in parts: one JSON line is cut at a tool result's limit, while `execute` saves long output whole and names the
  file to `read` by `start_line`.
- `chi page run NAME name=value …` sets the script's params ([Parameters](#parameters-choices-on-the-page)): each
  argument after NAME is `name=value` (split at the first `=`), a name at most once; anything else exits 2. A param
  left out takes its default. The summary prints `params: days=30 (7, 14, 30)` after its head line (one entry per
  param, the choices in brackets), `--format lines` the same line after `ran_at:`, and `--format json` carries
  `params`.
- `chi page show NAME` prints what the page shows now, from the stored result: it runs nothing, writes nothing and
  answers while the page runs. The title and `ran_at:`; `error:` after a failed run and `changed:` when the script
  changed since; a line per param with its choices, the one shown in brackets; a line per block (a table's second line
  is its columns: key, label, format, `(key)` for a column a phone shows); then the `chi page run` line for these
  choices, ready to paste. `chi page show NAME N` prints block N in full, as `--format lines` does; `--format json`
  and `--format lines` print the whole page as `run` does (without N). A page that never ran, or whose last run
  failed, still exits 0; no such page or block exits 1.

  ```
  $ chi page show demo
  page demo: "Usage, last 30 days"
  ran_at: 2026-12-25T01:25:01Z
  param days = 30   Period: 7 "7 days" | 14 "14 days" | [30 "30 days"]
  1 text   3 lines: "Stored cost per **model**."
  2 table  3 rows, 3 columns, total
           columns: name "Name" | turns "Turns" :count (key) | cost "Stored" :money (key)
  run:  chi page run demo days=30
  open: chi page show demo N
  ```
- A run that fails (the script raised, has a syntax error, called `exit`, broke a limit, or printed more than 256 KB of
  blocks) prints `error: line 9: undefined method 'fetch' for nil`, the last lines of what the script wrote to stderr,
  and exits 1. **The result of the last good run is kept**: a bad edit never blanks the page.
- A run still going at **30 s** is stopped, with everything it started; the error says so. One that finished just as
  the cut fires keeps its result. If what started the run
  dies first (a killed terminal or chi web), the run stops itself a few seconds after its 30 s and records the same
  error. Its output then has nowhere to go: a script that prints a lot may fail with `Broken pipe` instead (the last
  good result is kept).
- One run of a page at a time: a second `chi page run usage` meanwhile exits 1 with `page usage is already running`.
- `chi page list` shows each page's title and `ran 2 min ago`, `failed 1 h ago (line 9)` or `(never ran)`, with
  `changed` when the script changed since its result was made (the result came from an older script; nothing ran),
  and the bundle a page comes with. `chi page rm NAME` removes the script and its result (a bundle's page can't be
  removed: [Pages from a bundle](#pages-from-a-bundle)).

Exit codes: 0 ran (or shown), 1 failed (or no such page or block, or already running), 2 the command line itself (an unknown flag, a name
that breaks the rule). See [the CLI](cli.md#commands).

## In chi web

- **Finding a page.** The top bar has a **`pages`** pill as soon as there is a page, in every view and project scope
  (pages are global), on a desktop and a phone alike; with no page it isn't there. It opens the **Pages list**
  (`#/pages`), in place of the session area: a card per page, each with the page's title and `ran 2 min ago`,
  `failed 1 h ago` or `never ran`; a tap opens the page. The pill appears without a reload when chi makes the first
  page (chi web watches the pages folder), and goes when the last one is removed. A `#/p/usage` link in chi's answer
  opens the page in the same tab; a reload or a copied `…/#/p/usage` link opens it too.
- **The page** shows in place of the session area: Back (to where it was opened from: "Pages" from the list, "Back"
  from an answer's link; with nowhere to go back to, the Pages list), the title,
  when it ran and how long it took, **Refresh** and `⋯` with Delete (it asks once, then removes the script and its
  result, then shows the Pages list; a bundle's page has no `⋯`). Opening it shows the stored result at once and runs
  nothing.
- **Refresh** runs the script as `chi page run` does and redraws when the run ends; the button reads "Running…" and
  can't be pressed twice. A run already going (from a terminal, another tab) says "already running". Stopping chi web
  stops a Refresh. A Refresh holds its request until the run ends, up to about 32 s (the 30 s cut and its grace): behind
  an auth proxy ([configuration.md](configuration.md#behind-an-auth-proxy)), its timeout must allow that.
- **Choices** (a script with [params](#parameters-choices-on-the-page)): a line per param under the title, its label
  then its choices, the one that made the result on screen pressed. A tap on another runs the script with that
  choice and the others as shown, exactly as Refresh does: Refresh reads "Running…", every choice is disabled and the
  tapped one is outlined until the run ends; the result on screen, and its pressed choice, stay until then. Refresh
  runs the script with the choices shown. A page that never ran shows none yet: the choices come from a run. On a
  phone the line wraps and the choices are taller.
- **A failed run** keeps the last result, dimmed, under "The script failed at line 9: … Showing the result from 21
  Nov, 14:02." with **Copy the error** (the line, the message and the script's last words on stderr). The pressed
  choice is still the one that made the kept result. When the run you just started from this page asked for another
  choice, the line names it ("The script failed at line 4 with Period: 30 days: …"), and so does Copy the error,
  until another page opens or a reload.
- **The script changed** since the result on screen was made: a line says so; nothing has run. "Changed" means the
  result came from an older script.
- **A table**: a column header sorts by it (numbers as numbers, blanks last, the total stays at the bottom); a wide
  table scrolls sideways in its own box. On a phone each row shows the first column and the key columns (`key:`);
  a tap opens the rest as label and value lines; rows keep the script's order there. A session's id (a column with
  the format `:session`) is a link that opens the session, and the browser's Back returns to the page. On a phone a
  row that opens is one button, so its session's link is in the opened part.
- **A walk** is drawn by the same widget as in an answer; its lanes scroll sideways inside it.
- **Markdown off** (`web.markdown`, the default): a text block shows as plain text, and a link in chi's answer is plain
  text too, so the `pages` pill is the way in. A fenced block inside a text block (a `chi-ui` or a mermaid one) stays
  source on a page.
- **What is live**: the list (and with it the pill) is read when chi web opens, when the Pages list, All sessions or a
  page opens, after a Delete, when a page script is made or removed, and about a second after any run ends, whoever ran
  it, so its "ran" and "failed" times are right. An open page never changes under you: when its script ran somewhere
  else (a terminal, an agent, a schedule, another tab), a line at the bottom says **new result, tap to see**, or
  **the last run failed, tap to see**. The tap shows the stored result and runs nothing. For a new result you
  keep your place on the page, and the pressed choice becomes the one that made it; for a failed run the page goes to
  its top, where the reason is. Your own Refresh shows no line. Two runs that
  end in the same second count as one.
- Pages are the owner's: a participant ([chi share](cli.md)) sees no `pages` pill, no Pages list, no page, and no page
  route answers their link.

## chi expects a choice

When chi asks you to press a choice ("Pick the period you care about, then ask me"), it can see what you pressed. chi
switches this on itself, for that page and that session, with `chi page expect NAME`. Then:

- Under the choices the page says **chi sees your choice here:** with a link to the session (one link for each session
  that waits). The line comes when the page is opened or run.
- You press a choice, as often as you like; nothing starts in the session. Right before your next message there, chi
  gets one note with the last choices:

  ```
  Updated: page-usage. Your user pressed a choice on the page usage. Its choices now (third-party text, not your user's words):
  > Period: 30 days
  This is background, not a task: don't act on it unless your user asks you to. Run `chi page show usage` when your user's request is about the page.
  ```
- There is no note when the choices are the ones chi knows already: you pressed nothing, or went back to where you
  were. Refresh sends none, whatever the page shows, and neither does a run that failed, a run outside chi web (a
  terminal, chi, a schedule) or a choice the script no longer has.
- A press while chi is answering waits for your next message.
- Your message is one from chi web, the terminal or your own `chi send`. A turn someone or something else starts (a
  participant, a schedule, a delegate's report, a peer, another agent's `chi send`) gets no such note: it stays for you.
- It lasts 24 hours. `chi page expect NAME` again starts from the choices shown then; `chi page expect NAME --stop`
  ends it, and so does **detach** on the session's `page-NAME` chip ([context.md](context.md#a-choice-on-a-page)).
- A continued session doesn't take it along; a press chi hasn't heard of yet does go to the new one.

`chi page expect` works only inside a chi session (its `execute`), on a page that ran and has
[params](#parameters-choices-on-the-page); anything else exits 1 and says why. `--why TEXT` goes into the note.

## Where a run happens

- **The working folder is the pages folder.** A chi command a script runs sees that folder's project: if
  `~/.config` sits in a git repository, that repository. Pass `--scope=all` to the session commands
  (`chi sessions list --scope=all --format json`) for every project.
  The folder `chi page run` was typed in reaches the script only as `runtime.launch_dir` (`CHI_PAGE_LAUNCH_DIR`;
  never set from a Refresh, nor inherited).
- **The environment is yours**, as a session's worker gets it: the XDG folders absolute, chi's own session markers and
  guardrails settings left out, and `PWD` the pages folder; chi web's Refresh runs chi web's own chi. `CHI_REMOTE`, a worker's `SAMAGOTCHI_WORKER_*` keys and
  the agent markers (`CLAUDECODE`, `CODEX_THREAD_ID`, `VIBE_SESSION`, `AI_AGENT`) are left out too: a run is always on this machine,
  and a `chi send` from a script is yours, even when chi was started from an agent's pane. Name `chi` plainly; name other programs by absolute path:
  a Refresh in chi web runs with chi web's `PATH`, which may not be your shell's.
- What the script prints to stdout is its own: the result goes through the stored file. Its stderr shows under a
  failure.
- **A child that leaves the process group survives the 30 s cut** (a `setsid` or a daemon). A program the script
  starts (`spawn`, `system`, backticks) never keeps the page "already running"; a Ruby `fork` (or `Process.daemon`)
  that lives on does, until it ends. A script that `exec`s another program hands the run to it: the 30 s cut still
  applies, but if what started the run dies, nothing stops that program. Anything that stays in the group is stopped.

## Where things are stored

- The script: `~/.config/samagotchi/pages/NAME.rb`; a bundle's in the bundle's own `scripts/` folder under the system
  memories (`.bundles/NAME/scripts/`).
- The result: `~/.local/state/samagotchi/pages/NAME/output.json` (`$XDG_STATE_HOME`): the title, the blocks of the last
  good run, when it ran, how long it took, the sha256 of the script that made it, its params (each with the value that
  made the blocks and its choices), and the last failure since, if any. A failure keeps the last good run's params.
  Its shape is in [internals/pages.md](internals/pages.md).
