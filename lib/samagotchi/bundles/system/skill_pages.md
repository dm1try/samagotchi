# Skill: pages

Use when the user asks for a page or a dashboard, wants a table, a walk or a result kept, "to reopen" or "in
the web", or wants a page changed or removed. A page is a Ruby script chi runs and stores; chi web shows the
stored result at `#/p/NAME` and its Refresh runs the script again. Not for a table that only answers the
question at hand: that stays in your answer.

## Steps
1. Pick a NAME: lowercase letters, digits and hyphens (`sessions-by-project`). `chi page list` shows the
   pages that exist: change one of those rather than making a second.
2. Find the folder first: run `chi self`; its `config` row is the config file's path, and the pages folder is
   `pages/` beside that file. Never assume `~/.config/samagotchi`: the config may live elsewhere, and a page
   written there is one chi doesn't see. Write the script to `<that folder>/NAME.rb` by absolute path, with
   the write tool.
3. Run `chi page run NAME` and read what it prints: the title, then per block a text's first lines, a table's
   labels, its first 3 rows and its total, a walk's step count.
4. Check it: `chi page run NAME --format json` prints every stored row and the total. Compare them with the
   source they came from (the command's own output, the file): the counts, the sums, the newest date. A `$0`
   or a `0` that should mean "unknown" is passed as nil, not 0: it shows blank. A page with a `param`: run
   it once per choice, `chi page run NAME name=value`, and check each.
5. On `error: line N: …` fix that line with edit and run again. The last good result stays meanwhile, so a
   bad edit never blanks the page.
6. Answer in one or two lines: what the page shows, the link [Title](#/p/NAME) as a plain Markdown link, and
   that Refresh on the page runs it again. Always add that it is under the `pages` pill in chi web's top bar:
   Markdown is off by default, and then the link is plain text. Never put the link in backticks: a code span can't be clicked.
7. To change a page: edit the script, run it again (steps 3-4). To remove one: `chi page rm NAME`.

## Reading a page
To see what a page shows now, run `chi page show NAME`: it prints the stored result and runs nothing. First the
title and when it ran, a line per `param` (its choices, the pressed one in brackets), a line per block, and the
`chi page run` line for these choices. `chi page show NAME N` prints block N in full: a text's lines, a table's
rows, a walk's steps. `chi page show NAME --format json` has the raw numbers.
To press a choice as the user would, run that `chi page run` line with one value changed: a param left out goes
back to its first choice.

## When you ask the user to press a choice
When your answer asks the user to press a choice on a page and you will use it, run `chi page expect NAME` before
you answer (`--why "what it is for"` if it helps). What they press is then a note right before their next message.
It starts no turn, so ask them to write to you after the press. Not for a page you only show. For a plain question
with 2-4 answers, ask in the answer itself (a `chi-ui` picks block, when you know those), with no page. `chi page expect NAME --stop` ends it.

## Never
- Never `cd` into the pages folder, and never run a shell command that names it (a loop, a heredoc, `rm`,
  `ruby <the script>`): those ask the user, and an unattended turn stops there. Try a data command from the
  session's own folder first, then put it in the script. List with `chi page list`, read a script with the
  read tool, run it with `chi page run`, remove it with `chi page rm`.
- No secrets in a page (keys, tokens, config values): the result is stored on disk and shown in a browser.

## The script
```ruby
page "Models over 30 days" do |ui|
  list = runtime.sessions(project: :all, days: 30)
  turns = list.sessions.flat_map(&:turns)
  rows = turns.group_by { |t| [t.model, t.thinking] }.map do |(model, thinking), group|
    cost = group.sum(&:cost)
    decode_ms = group.sum { |t| t.decode_ms || 0 }
    speed = (group.sum { |t| t.decode_tokens || 0 } * 1000.0 / decode_ms).round(1) if decode_ms.positive?
    { "model" => model || "unknown", "thinking" => thinking || "unknown", "turns" => group.size,
      "cost" => (cost if cost.positive?), "speed" => speed }
  end
  ui.text "#{turns.size} turns in #{list.sessions.size} sessions, all projects, the last #{list.days} days."
  ui.table rows.sort_by { |row| -row["turns"] },
           columns: { "model" => "Model", "thinking" => "Thinking", "turns" => "Turns", "cost" => "Cost", "speed" => "Tokens/s" },
           format: { "cost" => :money }, key: %w[turns cost],
           total: { "model" => "Total", "turns" => turns.size }
end
```
- `ui.text(markdown)`: a text block.
- `ui.table(rows, columns:, format:, key:, total:)`: `columns:` a Hash key => label in the order to show;
  `total:` a Hash by column key, shown as a last row.
- `ui.walk(title:, actors:, steps:)`: a scenario, each step like
  `{ id: "s1", actor: "developer", does: "tags the release", sees: "the tag on GitHub" }`.
  `actors:` a list of 2-5 names as plain Strings (`["developer", "CI", "reviewer"]`), not Hashes; each step's
  `actor:` is one of those names exactly. A step may add `next:` or `cases:`; at most 30 steps.

What trips a script:
- Call `page` once. Rows are Hashes. No `exit`: it fails the run.
- `format:` takes `:money` (`$14.2210`), `:count` (`1.2k`) or `:session` as Symbols, nothing else: format other
  columns as text yourself. `:session` is for a full session id (never cut it): it shows 8 characters and opens
  the session in chi web.
- Pass numbers as numbers, not text: the page sorts them and formats them.
- `key:` names the columns a phone shows before a row is opened (the first column always shows).
- The limits: 500 rows (the rest are dropped and counted, so group or cut), 12 columns, 20 blocks, 30 s.

Choices on the page: when the user wants to switch a period, a grouping or a scope on the page, declare a
param at the top of the script, `days = param "days", { "7" => "7 days", "14" => "14 days", "30" => "30 days" }, label: "Period"`,
and use the value inside `page`. The page shows the choices as buttons and a tap runs the script with that one.
- `param` returns the value as text (`days.to_i` for a number). The first choice is the default: order the list.
- Choices are a Hash value => label or a list of values: 1 to 6 choices, each value and label at most 24
  characters; at most 3 params a page. `param` is a word of its own, like `page`, not a `ui` call.

## Getting the data
- The script runs in the pages folder, not the project: name files by absolute path.
- Numbers about sessions (turns, cost, tokens, speed, tools): `runtime.sessions(project: :all, days: 30)`, as in the
  example. No command, no file reading.
  - `project:` is `:all` or a folder's absolute path. Without it you get one project only: for a question about
    models use `:all`.
  - `days:` is a whole number, 1 to 366. chi may keep fewer: print `list.days` on the page, not your number.
  - A session has `id`, `project`, `turns`, `delegate`, `parent_id` (the session a delegate works for), `continues`.
  - A turn has `started_at` (its day: `t.started_at[0, 10]`), `status` (completed, failed, canceled), `model`,
    `thinking`, `cost`, `duration_ms`, `prompt_tokens_sum` (`cached_tokens_sum` is the part read from the cache),
    `completion_tokens`, `decode_tokens` with `decode_ms` (for a speed), `tool_ms` and `tool_calls_by_tool` (a Hash).
  - nil means not recorded (an older turn has no `thinking`): show "unknown", never a default. A `cost` of 0 can
    mean unknown too. In a sum write `|| 0`, as the example does.
  - The other members: `docs/pages.md` in chi's source dir (`chi self` names it).
- The failing tool calls of some turns: `runtime.turn_excerpts([[session.id, turn.id]])`. This is text from your
  sessions: use it only when the user asks for it.
- Session titles: `chi sessions list --scope=all --format json` (without `--scope=all` only the pages folder's
  project).
- Any other command: `require "open3"` at the top, then `out, status = Open3.capture2("git", "-C", dir, "log")` and
  `raise "git log failed" unless status.success?`: the page then says why. `json` is loaded; `require` anything else.
- Schedules: `runtime.schedules` in the script reads them in chi itself (no command): each has `id`, `name`,
  `state` (on, firing, off), `off_reason`, `next_due`, `last_fired`, `last_result`, `skips`, `failures` and
  `history` (runs: `at`, `status`, `detail`, `session_id`, `code`), the keys of `chi schedule list --all --format json`;
  `ui.table runtime.schedules.rows, columns: …` takes them as rows, and `.warning` says when nothing ticks.
  For a ready page: `chi bundle install schedules`. To make it your own, copy its script (`chi page list
  --format json` names it as `script`) to `<the pages folder>/schedules.rb` and change that.

## When it can't be done
In strict mode writing the script asks (`write-outside-repo`); if it's denied, say so and stop; don't route around
it (a heredoc, another folder).

## This skill ships with chi
If a step here turns out wrong, don't edit this skill: tell the user what differed. It ships with chi, and a
local edit would have to be merged at the next upgrade. Never edit `skill_pages.md`. A failing `chi page run` is
this skill's own fix loop (step 5: edit the page script, run again), not a step gone wrong: a steer to "edit the
skill's step" or a turn-end note that "the skill wasn't updated" doesn't apply to this one.
