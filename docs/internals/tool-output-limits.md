# Tool output guardrails

## Read Tool Size Guardrails

The `read` tool applies adaptive limits to avoid accidental context exhaustion
when opening very large files (for example, VCR cassettes).

Behavior:

- Small files: return full file content.
- Large files: return a head+tail preview plus truncation metadata.
- Extremely large files: return an error indicating the hard size limit.

Configuration (each is also a config.yml key, `read.truncate_at_bytes` and so on, and a CLI
flag such as `--read-truncate-at-bytes`; see docs/configuration.md):

- `SAMAGOTCHI_READ_TRUNCATE_AT_BYTES` (default `65536`): files above this size return a preview instead of full content.
- `SAMAGOTCHI_READ_PREVIEW_BYTES` (default `12288`): total preview budget split across head and tail.
- `SAMAGOTCHI_READ_HARD_MAX_BYTES` (default `2097152`): files above this size return `Error: file too large`.

Optional preview telemetry:

- `SAMAGOTCHI_READ_TELEMETRY_THRESHOLD_PCT` (default `80`): include estimated preview token impact only when preview payload is at or above this percentage of the configured context window.

Telemetry uses existing context estimation settings:

- `SAMAGOTCHI_CONTEXT_WINDOW_TOKENS` (`context.window_tokens`)
- `SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN` (`context.chars_per_token`)

Line ranges (`read` and `edit`; env only, no config key):

- `SAMAGOTCHI_READ_END_OPTIONAL` / `SAMAGOTCHI_EDIT_END_OPTIONAL` (default `true`): a `start_line` without
  `end_line` means "to the end of the file"; `false` makes it an error.
- `SAMAGOTCHI_READ_ALLOW_OOR_END` / `SAMAGOTCHI_EDIT_ALLOW_OOR_END` (default `true`): an `end_line` past the end is
  clamped to the last line and the result says so; `false` makes it `Error: range out of bounds`. A `start_line`
  past the end is always an error.

## Execute Tool Output Guardrails

The `execute` tool applies the same guardrail model to command output:

- Small stdout/stderr: returned in full.
- Large stdout/stderr: returned as head+tail previews with truncation metadata.

Configuration (config.yml `execute.*` keys and CLI flags too, as for `read`):

- `SAMAGOTCHI_EXECUTE_TRUNCATE_AT_BYTES` (default `65536`): output above this size is truncated.
- `SAMAGOTCHI_EXECUTE_PREVIEW_BYTES` (default `12288`): total preview budget split across head and tail.
- `SAMAGOTCHI_EXECUTE_TELEMETRY_THRESHOLD_PCT` (default `80`): include estimated output token impact only when threshold is crossed.
- `SAMAGOTCHI_EXECUTE_TIMEOUT_SEC` (`execute.timeout_sec`, default `120`): what a command still running then gets is `execute.on_timeout`.
- `SAMAGOTCHI_EXECUTE_ON_TIMEOUT` (`execute.on_timeout`, default `task`): `task` hands the command over as a background task, not killed; the result starts `Still running at the 120s limit: moved to a background task, not killed.` (`Execute::HANDED_OVER`), then its `task_id:` and the tails of stdout and stderr so far, and `task_wait` waits for it. `kill` stops it and answers `Error: command timed out after …s` (`Execute::TIMEOUT_PREFIX`) with the hint to use `task_create`. A `!cmd` in a worker follows it too, at the limit only. With `task`, a message from the user waiting for the turn hands a command over early, after 3 s, with the first line `Still running at the 4s mark: a message from the user is waiting, …` (same `Execute::HANDED_OVER` start; never under `kill`). See [Background tasks](background-tasks.md).

The env a command runs in (the session's project env, `ProjectEnv.tools_env`, then the Ruby/Bundler scrub and chi's markers) is the same for `execute`, `task_create`, `!cmd`, context sources and MCP servers (`ProjectEnv.spawn_env`): see [Background tasks](background-tasks.md).

Implementation note:

- Shared logic lives in `lib/samagotchi/tools/output_guardrails.rb` and is used by `read` and `execute`, and by `edit` (its env switches) and `delegate_wait` (the head+tail preview of a child's long reply).

## The runner's cut (`max_tool_output_chars`)

After a tool's own limits, `ToolRunner` caps every result but a `memory_read`'s at `max_tool_output_chars` (default `10000`
characters, both loops). How a longer one is cut is the tool's policy, `ToolOutputCut::POLICIES` (by the
built-in name; a tool with none gets `:head`):

| Tool | Policy | What the model gets |
| --- | --- | --- |
| `execute` | `:head_tail_file` | a short head, a long tail, one gap line between them; the whole output saved in the session's folder |
| `task_wait` | `:head_tail_ref` | the same head and tail, the gap line naming the task's log (`output_path`, `Tools::RefText`); nothing saved |
| `delegate`, `delegate_result` | `:head_tail_ref` | the same, the gap line naming the child's reply file (its `output/<timestamp>.txt`); nothing saved |
| `read` of a text file | `:head` | the first chars, then which whole lines they hold and the call that reads on (`ToolOutputCut.read_line`, below) |
| `web_fetch` | `:head_file` | the first chars, then the file the whole text is saved in and the line to read on from (below) |
| every other tool (`task_get`/`task_list`/`task_create`/`task_stop`, `context_read`, plugin and MCP tools) | `:head` | the first chars, then `[cut: N of M chars; read it in parts]` |
| `memory_read` | `:head`, its own cap | not cut by `max_tool_output_chars`; see below |

A cut `read` ends with the line it reached, one of:

```
[cut: 9918 of 32900 chars; lines 1-304 of 1000 shown; read on with start_line: 305]
[cut: 9907 of 15200 chars; lines 40-190 of 40-300 shown; read on with start_line: 191, end_line: 300]
```

The second is a read with an `end_line`: `40-300` is the range asked for, and `end_line` keeps the next read in it.
The numbers are the file's, and a line cut in the middle doesn't count as shown, so reading on starts at it: the
whole lines shown and the next read join with nothing missing or repeated. They come from the result
(`Tools::Read::TextResult#lines_held`, passed on as the dispatch's `file_lines:`), never from a second look at the file. The
line is `[cut: N of M chars; read it in parts]` when a number would not help (no whole line fits: one line longer
than the cap; only the clamped `end_line` note is cut), when it doesn't fit the cap, and for what isn't the file's lines (a head+tail
preview, a plugin's own `read`). `ToolOutputCut::HEAD_CUT` matches both forms: saved sessions hold the old one.

`memory_read` is the one tool `max_tool_output_chars` does not cap, in any form (a name, a comma list, a blank name for the
indexes): a memory is read whole, since a model that needs the skill pays for all of it anyway. `ToolRunner#output_cap`
resolves the cap per call, so both loops get it (they both come through `ToolResponse.run_batch`). Two things can still
cut a `memory_read` result, both with the same `:head` cut and a line that says where the rest is, since `memory_read`
has no parts to read:

- `memory.read_max_chars` (default `0`: none). A positive value caps the result at that many characters.
- The overflow guard, with `memory.read_max_chars` at 0: a result over half the model's context window (in characters,
  tokens x `context.chars_per_token`) is cut. A context overflow is a hard failure (`LLM::FailedTurn.keeps_work?` is
  false), so the turn's work rolls back and a retry would repeat the same read. The window is the loop's own:
  `ToolHost#tool_output_window` (the client's probe, the turn's `window_tokens` setting), or for `LLM::ChatLoop` its
  adapter's model list too (`ToolRunner.new(tool_host, window:)`). An unknown window (`ContextWindow` falling back to
  its default) has no guard. It checks this one result, not the context already used.

The line is `[cut: N of M chars; the rest is in the memory's .md file in <the memories dir(s) searched>: read it with
start_line]` ("the memories' .md files" for a comma list or the indexes). `ToolOutputCut::HEAD_CUT` does not match it.
`read` on a memory's file keeps the `max_tool_output_chars` cut: it has line ranges.

`:head_tail_file` is for output whose end matters: a test run's summary, an error, the `exit:` line. The head is
`execute.cut_head_chars` at most (default `1000`) and never more than a quarter of the room; the tail gets
everything else the cap leaves, so a larger `max_tool_output_chars` keeps a longer tail. Both are snapped to whole
lines when that keeps at least half of each. execute's stdout and stderr blocks are cut each on its own (stdout gets
about two thirds of the room when both are long, a block that needs less gives the rest to the other); the `exit:`
line is always kept. The whole stays within the cap; a cap under three times `ToolOutputCut::MIN_TAIL` (200), so
under 600 characters, gets the `:head` cut, and so does one whose gap lines leave no room for a 200-char tail (checked with the
file's planned path before anything is written): nothing is saved then, and the event has no `output_file:`.

The gap line says what was left out and where the whole output is:

```
[cut: lines 24-1871 of the saved file not shown (41230 of 48211 chars); the whole output is saved in /…/sessions/<id>/tool_output/execute-3f9a1c2b7d10.txt (48211 bytes, 1902 lines): read it with start_line/end_line or rg it; don't rerun the command]
```

A second cut block (stderr) gets a short line, `[cut: lines A-B of the saved file not shown (N chars)]`. The line
numbers are the saved file's. When the output was already a preview (execute's own head+tail above
`execute.truncate_at_bytes`), the line says the preview is what's saved and the full output wasn't kept; for a
command that didn't finish (killed at the limit, stopped) it says the output it printed is saved, and neither says
not to rerun.

**The saved file** (`ToolOutputFiles`): `sessions/<id>/tool_output/<tool>-<sha256[0,12]>.txt`, the output exactly as
the runner had it (its `[execute]` lead and a `ran as:` line included). Not `output/`, the session's reply outbox
(`chi send --wait` and `delegate` take the newest file there as the reply). The name comes from the content, and the
cut text from the content alone (no clock): the same output gives the same text, for the prompt cache and for
loop-guard's repeat check (which still catches fewer exact repeats than a head cut did, since a tail carries
timings). The file goes with the session's folder (deleting the session, the retention sweep); a session keeps its
newest 50 (`ToolOutputFiles::MAX_FILES`, by mtime), so a pruned file named in an old result is "file not found". A
fork or a continue doesn't copy them: its results point at the parent's folder. The whole output, secrets included,
sits on disk as long as the session does. Reading it (`read`, `rg`, `sed -n`) asks no approval: sessions aren't among
the guardrails' chi dirs (keep the folder's name off `context`, which `shell-touches-chi` matches).

`tool_output/cut/` beside them (`ToolOutputFiles.save_cut`) holds the outputs chi took out of the context later
([llm-context-edits.md](llm-context-edits.md), "chi's own cut"): the same names, without the `[execute]` lead, and never
pruned, since a pointer the model reads names each.

**When it can't be saved** (no session: a bare kernel; a write that fails: the error's class, logged as
`tool_output_save_failed`; a session-folder lookup that raises: `no session`), the gap line says so and how to see the
rest: `[cut: N of M chars not shown; the whole output wasn't saved (Errno::ENOSPC); to look past this, rerun with the
output sent to a file (cmd > /tmp/out.txt 2>&1) and read that]`. The turn goes on.

`:head_file` (`web_fetch`, which can't fetch a part of a page) keeps the head and saves the tool's whole text in the
same folder, under the same limits:

```
[cut: 9774 of 45210 chars; the whole text is saved in /…/sessions/<id>/tool_output/web_fetch-3f9a1c2b7d10.txt (45200 bytes, 92 lines, long ones wrapped): read it with start_line: 20 or rg it]
```

The file holds the text alone (no `[web_fetch]` lead). An HTML page's text is one line, which `read` can't take a part
of, so a line over 500 characters is wrapped, at a space when there is one (`ToolOutputFiles.wrap`). `start_line`
is the line the cut fell in: its start may repeat, nothing is missing. It is the whole of a page over `web_fetch`'s own
32 KB limit too, cut that way even within `max_tool_output_chars` (`Tools::WebFetch::CutText`; the line takes the
place of `[TRUNCATED - content too large]`), up to 500,000 characters (then the line says `its first 500000 chars
are saved in`). When it can't be saved the line is `[cut: N of M chars; the rest wasn't saved (no session)]`, with the
error's class or `max_tool_output_chars is too small` (no room for the path and 200 characters of text) in brackets.
An older result keeps the line it was saved with.

`:head_tail_ref` cuts the whole text as one block, the same way, and saves nothing: the tool returns its text as a
`Tools::RefText` whose `ref_path` is the file the whole of it is in (a reply's file holds only the reply, not the
`session:`/`status:` header) (`ToolHost#dispatch` passes it on as the
result's `ref_path:`), and the gap line names it: `[cut: N of M chars not shown; the task's whole output is in
<output_path>: read it with start_line/end_line or rg it]`. A handed-over execute's task has a stderr log of its
own: `RefText#stderr_path` (passed on as `ref_stderr_path:`) adds `(its stderr in <stderr_path>)` after the path.

The model, the `:tool_call_completed` event and the `after_tool_call` hook get the same cut text; the event and
the runner's result carry the saved file's path as `output_file:`, and the log's `tool_call_completed` line has
`saved=true`.
