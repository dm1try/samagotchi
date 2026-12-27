# Pages: the builder, the store, the runner

The user side is [pages.md](../pages.md). This is how a run happens and what it leaves.

## The pieces

| File | What |
|---|---|
| `lib/samagotchi/pages.rb` | `Pages`: the limits, the name rule (`check_name!`, the one check before any path), the folders, the resolver (`script_path`, `user_script_path`, `bundled`), the errors (`Refused`, `BadName`, `Missing`, `FromBundle`, `Busy`, each owning its message), the values `Stored` and `Failure` |
| `pages/builder.rb` | `Builder` (the script's `ui`: `text`, `table`, `walk`) and `TableBlock` (columns, formats, key columns, cells, the total) |
| `pages/store.rb` | `Store`: read, list, `record_run`, `record_failure`, `locked`, `remove`, `file_id`, `remove_temporary_outputs` |
| `pages/runner.rb` | `Runner.run(argv)`: the runner process's whole job; `Runner::Collector` (the script's `page`, `runtime`, `param`). Once the script got text of the sessions (`Runtime.new`'s block says so), a failure is saved as the error's kind and line, or the exit's status, without its words: an error quotes what it failed on. The words about an asked param's value stay |
| `pages/params.rb` | `Params`: a run's parameters (`#declare`, the script's `param`: its rules, each `Refused` naming the param; `#check!`, the asked-for names after the load; `#data`, the list as stored), strict or lenient. Requires nothing but `pages.rb` |
| `pages/runtime.rb` | `Runtime`, a script's `runtime` (`Runtime.new(page:)`, the run's page from `Runner::Collector.new(name)`): `#schedules` (`ScheduleList`, `Schedule`, `Run`, `Unreadable`), `#sessions` (`SessionStats.read`: `project:` a folder or `:all`, `days:` 1-366), `#turn_excerpts` (`TurnExcerpts.read`), `#follow_ups` (`FollowUps.read`), `#guard_blocks` (`GuardBlocks.read`), `#turns` (`SavedTurns.read`), `#launch_dir` (`Pages::LAUNCH_DIR_KEY`), `#settings` (the bundle's `settings:` keys of `ConfigFile.bundle_settings`), `#data_dir` (the bundle's plugin data folder, `Paths.plugin_data_dir`: the rule `Plugin::Context#data_dir` uses, with no mkdir) |
| `session_stats.rb` (core) | `SessionStats.window` (the one listing seat: window, filters, project pick, cap) and `.read` (its counts: `Listing`, `Project`, `SessionCounts`, `TurnCounts`, `FAILURE_KINDS`) |
| `turn_excerpts.rb` (core) | `TurnExcerpts.read`: given turns' failing calls (`Result`, `Excerpt`, `Call`), redacted and cut |
| `follow_ups.rb` (core) | `FollowUps.read`: the end of each answer and the start of the owner's next message (`Result`, `Pair`, `LeftOut`), redacted, then cut. The Corrections page reads `turns` now, so this goes after the next release |
| `guard_blocks.rb` (core) | `GuardBlocks.read`: the calls a guard blocked, facts about each and the next step (`Result`, `Block`). It finds a deny in a saved result by `Guardrails::Verdict::DENIED`, and a near miss by known-names' own words (`NEAR_MISS`; `spec/guard_blocks_spec.rb` checks them against the bundle), but names no guard. Facts come from the messages as stored, texts only with `include_text:`. What looks wrong is the page's to say. The Guards page reads `turns` now, so this goes after the next release |
| `saved_turns.rb` (core) | `SavedTurns.read`: the turns and their tool calls, one session at a time to a block (`Session`, `Turn`, `Call`, then `Result`): facts from the messages as stored, and with `include_text:` the texts, whole. It judges nothing and names no guard: what a guard's words mean is the page's. A text is cleaned when the page reads it, since redacting every text of a big window takes longer than a run may; what may not be read (a participant's turn, a hidden or masked step) is not in the values at all, and `inspect` and `to_h` give the facts only. Copies in a fork are marked per call (`Call#counted`), not dropped |
| `saved_calls.rb` (core) | `SavedCalls`: a step's calls with their results, the deny in a result and the guard it names; what `SavedTurns` and `GuardBlocks` share |
| `pages/bundled.rb` | `Bundled`: the pages installed bundles ship (a manifest's `pages:`), `Page#refusal` |
| `pages/launch.rb` | `Launch.run(name, timeout:, cancelled:, launch_dir:, params: {}, strict: true)`: the one launch path; sets `CHI_PAGE_LAUNCH_DIR` (`Pages::LAUNCH_DIR_KEY`, defined in `pages.rb` so the runner never loads this file) |
| `pages/text_form.rb` | `TextForm`: a stored page as text (`lines`, the whole page; `summary(block)`, a run's few lines; `tree` and `opened(page, n)`, what `chi page show` prints, from a `node` per block; `cell`, `params_line`, `stderr_tail`), one module per block type in `TYPES` (`Text`, `Table`, `Walk`). Requires nothing but `pages.rb` |
| `pages/expect.rb` | `Expect` (`chi page expect`): `start`, `stop`, `sessions(name)`, `push(name)`, `choices(page)`; below, "A session that expects a choice" |
| `page_command.rb` | `chi page run | show | list | rm | expect`: the command line; it prints what `TextForm` returns. `show` reads with `Store.read`: no run, no lock, nothing written |

`pages.rb` requires json, digest, time, `inline_widgets`, `paths` and `atomic_file`, and autoloads its parts. Nothing
it reaches at load requires the engine, the config, the web, the plugins, `ChildEnv` or `ProcessGroup`: the runner
loads it alone. `launch.rb` is the only file that needs `ChildEnv` and `ProcessGroup`, and nothing in `pages.rb`
requires it. Two parts load more, and only when used: `Runtime#schedules` requires `schedules.rb` (which reaches the
config, `SessionManager` and `ProcessGroup`; about 70 ms) when a script calls it, and `Bundled` requires
`installed_bundles.rb` (the config) when a name has no script of the user's. `Runtime#sessions` requires
`session_stats.rb` (the session file, analytics, `CardStore`'s constants, `SessionWindow` and so the config: 75
files, about 20 ms on the Studio) and `Runtime#turn_excerpts` `turn_excerpts.rb` (`SessionPaths`, `AnalyticsFile`,
`Redact`: about 1 ms). `#launch_dir` loads nothing, and `#settings` and `#data_dir` load the config only for a bundle's
page (whose run has loaded it already through `Bundled`). `spec/pages_runtime_spec.rb` pins it: a real runner process running a
user's page that never calls `runtime` has loaded no `runtime.rb`, `schedules.rb`, `config.rb`, `session_stats.rb`,
`turn_excerpts.rb`, `follow_ups.rb`, `guard_blocks.rb`, `saved_turns.rb` or `launch.rb`, and one calling `runtime.settings`, `runtime.launch_dir` or `runtime.data_dir` no `config.rb`.

**The resolver.** `Pages.script_path(name)` is the script a name runs: the user's `NAME.rb` when it exists, else the
page of that name an installed bundle ships (`Bundled.find`), else the user's path (no such page). Every read and run
goes through it (`Store.read`/`script_sha`, `Launch`, `Runner`, `PageRoutes`). `Store.remove` never does: it deletes
only `Pages.user_script_path(name)`, and with no user script a bundle's page raises `FromBundle` before anything is
touched (`pages_bundled_spec` checks the bundle's file is still there). `Store.list` is the user's names (the pages
folder) and `Bundled.all`'s, one per name. `Stored#bundle` is the bundle whose script runs (nil when the user's runs,
so a shadowing copy reads as the user's) and `Stored#script` its path.

**Bundle pages** (`Bundled`, from the install records like `BlockRenderers.for_installed`, so chi web loads no plugin):
each usable `InstalledBundles.standings` record's `manifest.pages` (`InstalledBundles::Manifest#pages`: the kept
`manifest.yml` only, never the record's mirror, since a key a later manifest gains is never mirrored), the first
bundle by name winning a name; an unreadable or too-new bundle ships none. Since `pages:` isn't mirrored, a kept
`manifest.yml` that is edited, stale or missing (`InstalledBundles::Manifest#standing`), or a `pages:` that doesn't
parse, ships no page either: `Bundled.unread` logs `bundle_pages_unread` (bundle, why) once per process when the kept
file names `pages:` (or the key failed), and `chi bundle status NAME` says the file is edited. `Page#refusal` is
`InstalledBundles::Dir#file_refusal(:scripts, …)` against the recorded sha: `Launch.run` checks it under the lock and,
on one, records it as the run's failure and starts nothing. A bundle page whose installed script is gone is still
a page (`Pages.exists?`, which `Launch.run` and `GET /api/pages/NAME` ask): its run fails with the `file_missing`
refusal, not "no page". `Pages::Missing` owns the "no page" text of every surface and adds `Bundled.why_missing(name)`:
the first bundle, installed then shipped, whose raw `manifest.yml` lists the page, and what to run for it (nothing for
a name no bundle has; a lookup that fails is logged as `page_reason_unknown` and adds nothing). A too-new bundle's step is
`ThisChi.update_step`, since `chi update` updates the chi home and not always the chi that runs. A bundle page's run
loads `installed_bundles.rb` in the runner too (its `Pages.script_path`), accepted: the shipped one loads the schedules anyway.

## The one launch path

`chi page run` does not run the script in its own process. `Launch.run` starts the runner, exactly as chi web's
Refresh does, so a page that passes from the terminal passes on Refresh (the spike saw two paths give a
script 152 against 73 preloaded libraries and a stale `PWD`). It costs about 70 ms more per terminal run.

1. `Pages.check_name!`, then the script must exist (`Missing`), then `Store.locked(name)`: a non-blocking `flock` on
   `<state>/samagotchi/pages/NAME.lock`, beside the page's folder so `remove` can delete the folder while holding it.
   Held: `Busy` ("page NAME is already running"). The order means a typo leaves no lock file behind. `locked` yields
   the lock's io.
2. `ProcessGroup.spawn(env, RbConfig.ruby, "-I", <this chi's lib>, "-e", 'require "samagotchi/pages/runner"; exit
   Samagotchi::Pages::Runner.run(ARGV)', NAME, TIMEOUT, DEADLINE, OPTIONS, 3 => lock)`, in a group of its own, `chdir:` the
   pages folder, stdin closed, the lock on fd 3. OPTIONS is one JSON object, `{"params": {…}, "strict": true}`: the
   values asked for (no shape check in `Launch`: the callers check, the CLI's parse and the route, and the runner
   checks them against the script) and the kind of run. Nothing goes through the environment. The env is a worker's changes
   (`SessionManager::WorkerCommandPart#spawn_options`, private in `session_manager/worker_command.rb`):
   `ChildEnv.unbundled` (an installed gem's Bundler changes undone),
   `ChildEnv.unset` (the spawner's guardrails settings and session markers), `Launch.cleared_keys` unset
   (`CHI_REMOTE`, every `SAMAGOTCHI_WORKER_*` key and the vendor agent markers `AgentCaller::VENDOR_MARKERS`:
   `CLAUDECODE`, `CODEX_THREAD_ID`, `VIBE_SESSION`, `AI_AGENT`, read from those constants, and `CHI_PAGE_LAUNCH_DIR`), then
   `CHI_PAGE_LAUNCH_DIR` set to the caller's `launch_dir:` (`chi page run`'s `Dir.pwd`; a Refresh passes none, so it
   stays unset), `Paths.absolute_xdg`, and `PWD` set to the pages folder (spawn's `chdir:` doesn't change it). So a run never goes remote, never looks like a worker's child,
   and a script's `chi send` is the owner's even from a chi web started in an agent's pane. "This chi's lib" is
   `File.expand_path("../..", __dir__)` from `pages/launch.rb`: a checkout and an installed gem alike.
3. stdout and stderr are each read by a `ProcessGroup::PipeReader` (64 KB, the tail kept).
4. The wait polls `Process.wait2(pid, WNOHANG)`. At the timeout (30 s) `ProcessGroup.stop` TERMs the group, CONTs it,
   waits a grace, then KILLs, with a `stopped:` that reaps (an unreaped zombie counts as alive to the default check).
   Descendants that moved to a group of their own are found and stopped too (`walk:`); one that left the tree
   (`setsid` and its parent gone) survives: the stated limit. `cancelled:` (a callable, chi web's "am I stopping?")
   is polled in the same loop: true stops the group the same way, recorded as "the run was stopped".
5. After **any** exit the group gets a KILL (a script's background child would hold the pipes open), and the readers
   are bounded (`reader.wait(grace) || reader.kill`).
6. The runner wrote the output file, or the launcher records the failure itself: the cut ("the script was stopped
   after 30 s"), or "the runner ended without a result" (with stderr's last line) when the exit status is not 0 or 1
   or the file is the one that was there before. A timeout cut is skipped when the run wrote its result and exited
   0 or 1; a failure the runner already recorded is never overwritten. "The one that was there before" is the file's
   inode
   (`Store.file_id`): `AtomicFile` renames a new file in for every write, so a run that wrote changes it even within
   one second.
7. An interrupt or an exception stops and reaps the group in `ensure`; the lock is released by the `File.open` block.

**A launcher that dies mid-run** (chi web or a terminal killed with `KILL`) runs no `ensure`. The runner holds the
lock too (the flock is shared through fd 3), so the page stays "already running" while it lives, and it ends itself:
its `DEADLINE` is the timeout + `Launch::GRACE_SECONDS` + `Launch::DEADLINE_MARGIN` (2 s) from its own start, later
than the launcher's cut, which wins whenever the launcher is alive. At the deadline a thread in the runner records
the cut itself ("the script was stopped after N s") and KILLs the runner's group. So a killed launcher leaves at most
one bounded run. A Ruby thread can't fire while a C extension holds the GVL: such a script outlives its deadline
until the call returns (accepted). The runner's stdout and stderr are pipes whose reader died with the launcher: Ruby
ignores SIGPIPE, so the script's next output that reaches the pipe (a large one, or `$stdout.sync`) raises
`Errno::EPIPE`, recorded as the script's failure at that line (the good blocks stay; small output stays buffered and
only fails at the exit, after the result is written). Accepted: the run stays bounded, only the error's words mislead.

`ContextFetch#run_command`, `#wait` and `#stop_group` are the model this follows.

## The runner

`Runner.run(argv)` (requiring `pages/runner.rb` runs nothing) first makes fd 3 close-on-exec, so the lock is the
runner's alone: a program the script execs (`spawn`, `system`, backticks), even one that leaves the group and
outlives the run, never inherits it (it would keep the page "already running" for good). A `fork` without an exec
(`Process.daemon` too) keeps fd 3 and holds the lock while it lives: the stated limit. A script's own `exec` replaces
the runner: the lock goes (close-on-exec) and so does the deadline thread; a live launcher still cuts it (it stays in
the group), but after a dead launcher the exec'd program runs unbounded while the page is runnable again (the same
limit). It arms the deadline when argv carries one (a write of the result and the deadline's record take one mutex,
and the write sets a done flag under it, so a result written before the deadline fires is never overwritten), checks
the
name and the script, then
`load(path, dsl)`: the wrap module is a fresh `Module` defining only `page`, `runtime` (the Collector's
`Runtime`, made on the first call) and `param` (the Collector's `Params#declare`), so the script's own `def`s land in it, not on `Object`. `page(title) { |ui| … }` makes a `Builder`; a second call raises `Refused`. After the load, no `page` call
fails the run too, and so does, strict, a value asked for under a name no `param` declared (`Params#check!`).

**OPTIONS**, argv's fourth entry, is parsed inside the rescue: a missing one means no values, strict (a runner started
with NAME alone, and a chi web started before an in-place upgrade, pass three); one that doesn't parse to that shape
is "the run was started with malformed options", recorded as the run's failure, never a crash without a record.
`param` returns the asked-for value when it is one of the choices, else the default (the first choice). **Strict**
(`chi page run`) fails the run instead: `param days is "90" (use 7, 14 or 30)`, `the script has no param "dayz" (it
has: days)`, `the script takes no params`. **Lenient** (chi web's run) drops such a value or name: the page can only
ask for what an earlier run stored, and the script or its data may have changed since. Either way only a listed
value reaches the script. Every message is written once, in `Params`, where it is raised. The three asked-value
failures raise `Params::AskedRefused`, a `Refused` whose recorded failure carries no line: the mistake is in the run's
values, not in a script line.

It rescues `StandardError`, `ScriptError`, `SystemExit`, `SystemStackError` (endless recursion) and `NoMemoryError` (never a `SignalException`: a TERM is the launcher's cut,
recorded by the launcher). The line is the first backtrace entry inside the script file (the exact path given to
`load`), or for a `ScriptError` the `path:LINE:` at the start of its message's first line, which every Ruby gives; the
message drops that prefix. An `exit 3` is "the script called exit 3". A good run goes through `Store.record_run`, which
refuses an output over 256 KB (`Refused`, recorded as the failure). Exit 0 ran, 1 the script failed, 2 no such page.
The result reaches the launcher through the file only: a `puts` in a script corrupts nothing.

## The output file

`<state>/samagotchi/pages/NAME/output.json`, written with `AtomicFile.write`, 0600 in a 0700 folder (`Store#write`, every
page and every write: a page's blocks can hold what it read, a query log or a turn's text, and the state dir is 0755):

```json
{"name": "usage", "title": "Usage, last 7 days",
 "blocks": [{"type": "text", "text": "…"},
            {"type": "table",
             "columns": [{"key": "model", "label": "Model"},
                         {"key": "cost", "label": "Stored", "format": "money", "key_column": true}],
             "rows": [["claude:sonnet-5-5", 14.221]], "total": ["Total", 18.1252], "dropped": 0},
            {"type": "walk", "data": {"title": "…", "actors": ["…"], "steps": ["…"]}}],
 "ran_at": "2026-11-23T10:00:00Z", "duration_ms": 412, "script_sha": "<sha256 of the script that made the blocks>",
 "error": null,
 "params": [{"name": "days", "label": "Period", "value": "30",
             "choices": [{"value": "7", "label": "7 days"}, {"value": "30", "label": "30 days"}]}]}
```

- `params` is the good run's declarations (`Params#data`, written by `Store.record_run(…, params:)`): `label` is the
  effective one (the name without `label:`), `value` the one that made the blocks; `[]` for a script with none.
  `Store.read` keeps only well-formed entries; an older file with none reads as `[]`. A failure leaves it alone
  (`record_failure` is unchanged), so the pressed choice always matches the blocks. An older chi drops it on read and
  keeps it in the file on its own failure write.

- A failed run rewrites only `error`: `{"message", "line" (Integer or null), "at", "script_sha"}`. The blocks, title,
  `ran_at` and `script_sha` stay those of the last good run, and fields this chi does not know are kept in the file
  (dropped only by `Store.read`). A good run sets `error` to null. `Store.record_failure` is
  the one writer of a failure, for the runner and the launcher alike, always under the page's lock.
- Before any good run there are no blocks and `ran_at` is null.
- A table's `format` is stored, not applied: cells stay raw numbers so the page can sort them. `key_column` marks the
  columns a phone shows besides the first (never marked).
- `Store.read` gives a `Stored`: the fields, `state` (`:never_ran`, `:ok`, `:failed`) and `changed?` (the script's
  sha256 now differs from `script_sha`). "Changed" means only this: the result on screen came from an older script;
  every surface uses `changed?` as it is, never a meaning of its own. A missing or unreadable file reads as never ran; keys this version doesn't
  know are dropped on read (a newer chi's file reads fine).

## The data entry into InlineWidgets

`ui.walk` hands its Hash to `InlineWidgets.check("walk", data)`, the same `Schema` the chat's YAML goes through, so the
same widget draws it ([inline-widgets.md](inline-widgets.md#the-data-entry)).

## chi web

**The routes** (`web/page_routes.rb`, `Web::PageRoutes`, its `ROUTES` splatted into `App::ROUTES` on the models row),
all the `pages` action, only the owner's role's: a participant's token gets 403 `not_permitted` (`participant_gate_spec` sweeps them). The name capture is
`([^/]+)`, checked with `Pages.valid_name?` before any path is built; a name that breaks the rule is no such page.

| Route | Answers |
|---|---|
| `GET /api/pages` | `{pages: [{name, title, state, ran_at, failed_at, changed, error_line, bundle}]}`, by name (`Store.list`) |
| `GET /api/pages/NAME` | the page (below); 404 `page_missing` with no script. Runs nothing |
| `POST /api/pages/NAME/run` | `Launch.run(name, timeout: 30, cancelled: -> { !@server_running.call }, params:, strict: false)` inside the request; the page as after the run, with `stderr` (its last 2 KB) when it failed. An optional body `{"params": {"days": "30"}}` (no body: no values, as an older cached app.js posts); the raw body is read, since `parse_json` answers nil for an empty body and bad JSON alike: one that isn't an object, whose `pressed` (true from a tapped choice, below) isn't a boolean, or whose `params` isn't a Hash of String => String, is 400 `bad_params`, as are more than `Pages::MAX_PARAMS` params or a value over `Pages::MAX_CHOICE` characters (the values go into one argv JSON, `Launch#command`: a huge body would fail the spawn, E2BIG, a 500; the caps are what a script could declare anyway). 409 `page_busy`, 404 `page_missing`, 503 `server_stopping` (chi web's stop ended it: "the run was stopped") |
| `DELETE /api/pages/NAME` | `Store.remove`: `{removed: NAME}`; 409 `page_busy`, 409 `page_bundled` (a bundle's page, `FromBundle`), 404 `page_missing` |

The page: `{name, title, state, ran_at, duration_ms, changed, bundle, changed_after_failure, script_changed_at, error:
{message, line, at} | null, blocks, params, expecting}` (`params`: `Stored#params`, the last good run's; `expecting`:
`[{id, title}]`, `Expect.sessions`). `bundle` (`Stored#bundle`) makes `page_view.js` leave out `⋯` and its Delete;
an older cached app.js still offers it, and the 409's message shows in its toast. `changed` is `Stored#changed?`; `changed_after_failure` says the script differs
from the one that failed (so the page needs no sha); `script_changed_at` is the script's mtime. A text block carries
`html`, the `MarkdownRenderer`'s sanitised render, when rendering is available (`web.markdown`), else `text` only.
The error codes' `detail` is the exception's own message.

**The capability** `pages` (`Web::Viewer::CAPABILITIES`, never a participant's) makes the pill, the list, the view and
the link handler (`pages_wiring.js`, one call in app.js; the pill is `viewer.control(#pagesBtn, "pages")`); without it
none is made and no page call goes out (`viewer_boot.test.js`).

**The page's modules** (`lib/samagotchi/web/public/`): `page_route.js` (`pageHash`, `pageNameFromHash`, the open rule:
never a participant's, never without `pages`), `views.js` (reads the page hash and the list's `#/pages` before the
session intent: `body.page-view` / `body.pages-list`, `openPage` / `closePage` / `leavePage`, `openPagesList` /
`closePagesList`, where a page or the list was opened from kept in its history entry (`history.pushState({from})`:
`pages`, `sessions`, `back`, `pill`; Back and its label read `history.state.from`, so Back and Forward keep them;
an entry with no state was typed or replaced and leaves for the list, or the session), the pill's `aria-pressed`, the session hash not written while either is open, a session picked
leaving it; a page with nowhere to go back to, or gone, lands on the list), `pages_model.js` (the page's one list of
pages: `load` shares a read that is out, `reload` asks again, a failed read keeps the last list; DOM-free),
`pages_wiring.js` (the model, the pill, the list, the view and the links; when the list is read),
`pages_list.js` (the Pages list, `#/pages`: its hash, its cards in `/api/pages`'s order), `page_view.js` (the header, the params' choices, the states, the calls; an answer for a page no longer open is
dropped, `latest.js`), `page_model.js` (the words: meta, the failed and changed lines, Copy the error),
`page_newer.js` (whether the list's row has a newer run than the page on screen, and the line's words; pure),
`page_params.js` (the stored params, the values shown, the words naming what a run asked for), `page_blocks.js`
(text, walk in a widget host with `drawWalk`, an unknown type as one muted line), `page_table.js` and
`page_table_model.js` (cells, sort, the phone's rows), `exact_json.js` (the page view reads a page's JSON with it: a
whole number past 2^53 is a BigInt, so a long id is shown and sorted exactly), `page_session_cell.js` (which cells of a `:session` column name a
session, the rule of `Pages::SESSION_ID`; `page_table.js` draws a plain `#/s/` link and no click handler: `select(id)`
would replace the page's history entry and Back would skip the page), `page_links.js` (the
delegated click on the turn roots and the page view for `#/p/` anchors), `pages.css`. What a script wrote reaches the
page as text or attributes, never as markup, except the server's sanitised `html`.

**The choices.** A `.pg-params` block between the header and the state lines, a `.pg-param` (`role="group"`,
`aria-label` its label) per param, a `<button aria-pressed>` per choice, the stored `value` pressed; none for a page
that never ran or has none. A tap and Refresh are one function (`runPage(values)`, Refresh's handler wrapped so the
click event never becomes the values; the exported `refresh` is `() => runPage()`): the shown values, one changed for
a tap, posted as the body; a page with no params posts exactly `{method: "POST"}`. While it runs (`running`) every
choice is disabled; the view's `asked` marks the tapped one pending. `asked` is the view's own memory: kept after a
failed answer (the failure line and Copy the error name the asked choices that differ from the kept result's:
`failureParts(page, asked)`, `errorCopy(page, stderr, asked)`), cleared by a good answer, a refused run and another
page; nothing stored, so a reload reads the line as stored. A good answer whose params differ from what was asked
(the script no longer has a choice: the lenient run took the default) toasts what ran instead
(`ranInstead`: "Ran Period: 7 days: 90 days is no longer a choice"; `askedText` finds the differing ones). A page reopened while its run goes has `running` from
the `runs` map and no `asked`: disabled, no pending mark.

**The list is live, a page says when it is old.** Once a tick chi web's session hub (`SessionHub#check_pages`) stats
the scripts folder (`Pages.scripts_dir`: a script made, renamed in or removed; an editor's temp file or a data file
beside the scripts counts too) and each page's `output.json` under `Pages.state_dir` (inode, mtime, size: every end of
a run, good or failed, is a new file renamed in by `Store.write`, whoever ran it). A change in either is one `pages`
event (no data) on `GET /api/events`. Never on the first look; a folder that appears or goes is a change. The cost: a
folder read and a stat per page each tick with no file opened, and one `GET /api/pages` per open tab after a run. A
page folder's own mtime isn't used: the write's temporary file moves it before the result is there. The page reads
the list again on that event and on every snapshot (the first one shares the boot read while that is out; a later one is a reconnect: the hub has no replay); with no hub stream (no `EventSource`, the list's fetch fallback) the list is read only when a view opens.

Every list read also goes to the open page (`page_view.js` `listed(rows)`), which compares its row with the result on
screen at each draw and stores nothing (`page_newer.js` `newerRun`: the later of `ran_at` and `failed_at` must be
*later than* the page's own, so a list read before the page's own Refresh is no news). Newer, and no run of this view
going: the `.pg-newer` line, the view's last child, a sticky box of no height whose button hangs over room the view
always keeps at its end (`--pg-end`, pages.css), so nothing on the page moves when it comes or goes; a toast sits above
it. A tap (`see()`) reads `GET /api/pages/NAME`, runs nothing and redraws as after a Refresh (sorts kept by column
count, opened rows closed, a walk from its start). A good result keeps the scroll place; a failed one scrolls the view
to its top at once, where the failure line is (a Refresh or a choice that fails keeps the place). Its answer is dropped when the page closed, a run of this view
started, or it is older than the page on screen. A page deleted elsewhere has no row, so no line; one deleted between
the line and the tap leaves as a Refresh does. Times are whole seconds: two runs ending in one second count as one.

## A session that expects a choice

`chi page expect NAME` (`Pages::Expect`) keeps no record of its own: it is a pushed source `page-NAME` in the session's
context folder (a name over 40 characters is cut and ends with 8 digits of its sha256) with one more field, `expects`:
`{page, text, serial}`, the page's full name, the choices it showed (the starting text) and the snapshot's serial then.
How such a source is delivered: [attached-context.md](attached-context.md#a-held-source).

- **The text is the choices only** (`Expect.choices`), a line per param by its labels. No data and no `ran_at`: a run
  with the same choices is the same text, so the same revision, so nothing.
- **chi web pushes** (`PageRoutes#choice_pressed`), after a good run that a press asked for only: `choose()` posts
  `"pressed": true` beside the params, a Refresh (and an older cached app.js) doesn't, so a page a terminal or chi put
  on another choice is never told as the user's press. Not when a value posted isn't the one used (the lenient run took
  the default). `Expect.push` finds the sessions with one glob over `context/sessions/*/page-NAME.json` and leaves out
  an archived one (a continued one is), one whose `created_at` is over 24 h ago, a muted one and one that doesn't read.
  It reads the stored page again and pushes through `SessionAccess::Local#context_push`, all under one mutex, so two
  quick runs end with the newer choices. Whatever goes wrong there (`:continued`, `:busy`, an exception) is a log line
  (`page_choice_not_pushed`, `page_choice_push_failed`, `page_choice_failed`), never the run's answer.
- **The page's line** (`page_view.js` `expectingTemplate`) is drawn from `expecting` when the page has params: read
  with the page and with a run's answer, so a page already open when chi starts to expect shows it at its next read.
- The note starts no turn.

## chi's side: the skill

What chi knows about pages is one memory, the system bundle's `skill_pages.md` (an index line in every prompt, the
text read on demand), and the `chi page` line in `self_map.md`. The skill reads a page with `chi page show`. `spec/pages_skill_spec.rb` runs the skill's example
through `Runner::Collector`'s DSL and pins every command, `ui` call and limit it names to the code; a change to the
skill's text regenerates the turn goldens (`UPDATE_PROMPTS=1`).

The eval behind it (2026-11-23, the local Qwen3.8-Flash-Next, `chi -p … --non-interactive` in isolated dirs, N=5 per
task): 14 of 15 pages ran and showed the reference numbers, no ask was raised, and the task that doesn't name the
skill read it 5 of 5 times; without the skill (`--mute skill_pages`, N=3) 1 of 3 made a page. The archive is the
owner's `~/.claude/plans/evals/0016-pages-skill/`.

## Later builds

- `runtime` has `schedules` (its first page: the schedules bundle), `sessions`, `launch_dir` and `settings` (the reflect
  bundle), `data_dir` (the knowledge bundle), and, experimental, `turn_excerpts`, `follow_ups`, `guard_blocks` and `turns`
  (the reflect bundle). A method comes with its first caller, and with its entries in `BundleCommand::PageCalls::MEMBERS`:
  [testing.md](../testing.md#the-plugin-api-list).
  `launch_dir` is not a page parameter: it is only where the run was typed.
- Parameters are fixed choices only: no free text or dates, no result kept per choice, no choices on the Pages
  list's cards, no `default:` keyword, nothing stored about a failed run's asked-for values.
- Not planned yet: picks on a page, a live install (the hub watches the pages folder only, so a bundle's
  page shows on the next list read).
