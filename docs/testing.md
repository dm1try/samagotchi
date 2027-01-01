# Testing

```sh
bundle exec parallel_rspec -n 8 spec lib/samagotchi/bundles/*/spec   # Ruby specs, both roots, in parallel
script/spec-map record [-n N]     # the same full suite, recording the spec map (below: When the full suite runs)
bundle exec rspec spec lib/samagotchi/bundles/*/spec                 # the same, plain
bundle exec rake bundles:specs    # the shipped bundles' own specs, on the bundle test kit alone
npm test                          # web frontend specs, including the new-module exports ratchet
npm run lint                      # web frontend: undefined names and unused imports (ESLint; CI runs it)
npm run e2e                       # web UI happy paths in Chromium, fake model (once: npx playwright install chromium)
npx playwright test spec/e2e/stage.spec.js   # one e2e file (the root playwright.config.js is the suite's)
bundle exec rake lint             # RuboCop and script/load-check --strict: no offenses, no findings (CI runs it)
```

Run `bundle exec rubocop -a` on the files you changed before committing: every enabled style cop follows the
code's own style and has a safe autocorrect, so `-a` fixes them. What it leaves is a Lint finding (a possible
bug) or a broken spec: fix it, or disable that line with the reason (`# rubocop:disable Cop -- why`).
`.rubocop.yml` says why each cop that is off is off.

`npm run lint` is the web frontend's twin, for the modules in `lib/samagotchi/web/public/` (not `vendor/`): ESLint
with two rules only, `no-undef` (a name used but never imported or declared: a dropped import) and `no-unused-vars`
(an import or variable left over), over the browser's globals (`eslint.config.js`). It is a missing-name guard, not a
style pass: add a rule only for a bug class it would have caught. It runs in about 2 s, in CI's `npm test` job and in
`rake release:check`; `rake lint` stays Ruby only (RuboCop and the load check: CI's rubocop job has no node). A name that is also a browser
global (`name`, `status`, `open`…) passes even when its import is gone: give an export such a name only with care.
It also caps every web module's size and `app.js`'s own, lower (`max-lines`; see docs/internals/web-frontend.md).
It also checks `spec/e2e/` for two things: `no-unused-vars`, and the Playwright twin of `Samagotchi/SpecSleep`: no `page.waitForTimeout`.
Wait for the state (a locator's `expect`, `data-phase`, an animation's end through `waitForFunction`); time the page
keeps (a pointer's dwell, a hold) runs on Playwright's `page.clock` (`install`, then `pauseAt` and `runFor`: the
stage's hand-off dwell in stage.spec.js); a pause that is the behaviour outside the page (a slow post held in a
route) carries `// eslint-disable-line no-restricted-syntax -- why`. And in the seven
modules that hold the owner page's session state, one more: no write into `current`, `store.current` or `state()`
in place (`samagotchi/session-writes`; the store is the write path, see internals/web-frontend.md, The session store).
In `spec/web/public/`, one rule only (`samagotchi/dom-null-asserts`): no `assert.equal(domNode, null)`. When it fails,
node's assert formats the happy-dom node, whose graph (its document, its window) takes minutes and gigabytes, so
`npm test` hangs instead of failing (`--test-timeout` doesn't end it). Write `assert.ok(x === null)` (or `=== undefined`),
which names the expression and fails at once. The rule sees a DOM lookup by its shape (`querySelector`, `closest`,
`parentElement`…); a helper that returns a node (`h.input()`) isn't seen, so the same form goes there by hand.

Locally `npm run e2e` runs one worker per two cores, 12 at most (`LOCAL_WORKERS` in `spec/e2e/playwright.config.js`;
36 cores: 4 workers 237 s, 8 139 s, 12 109 s); `npm run e2e -- --workers=N` wins. CI keeps 2.

CI splits the suite over three e2e jobs with Playwright's `--shard` (`matrix.shard` in `ci.yml`): each runs a third of the
tests on its own runner, and a red one doesn't stop the others. `npm run e2e -- --shard=2/3` runs the same third locally.

An e2e job keeps the tests, chi and the fake model on the runner but runs Chromium in Playwright's image
(`mcr.microsoft.com/playwright:v<version>-noble`, `playwright run-server` on the host network); the tests connect
to it with `PW_TEST_CONNECT_WS_ENDPOINT`, and traces and the report stay on the runner. Nothing is installed with
apt. The tag is the installed `@playwright/test`'s version, read at run time, so bumping it in `package-lock.json`
moves the image too (`spec/ci_playwright_image_spec.rb` keeps a pinned tag out of the workflow). To run the suite
that way locally: `npx playwright run-server --port 3333`, then `PW_TEST_CONNECT_WS_ENDPOINT=ws://127.0.0.1:3333/ npm run e2e`.

No spec reads your own setup. The suite points `XDG_CONFIG_HOME` and `XDG_STATE_HOME` at temp folders,
clears your `SAMAGOTCHI_*` environment, and keeps every spec off the network (WebMock). `TMPDIR` is a folder of the
run's own (`SPEC_TMPDIR`, removed at the end), so a spec's bare `Dir.mktmpdir` or `Dir.tmpdir`, and what chi writes or
sweeps beside it, never touches your real `$TMPDIR`. A spec can't assume that path's length: it is your `$TMPDIR`'s plus one folder.
It also clears what tells git which repo to act on (`GIT_DIR`, `GIT_WORK_TREE`, the rest of
`git rev-parse --local-env-vars`: `GitEnv`), first thing in `spec_helper.rb` and as the bundle test kit's
adapters load, so a run from `git rebase --exec`, `bisect run` or a hook can't reach the real repo through a spec's git.
`npm run e2e` clears the same list as `spec/e2e/support/env.js` loads, asked of git. chi's own git calls on a folder chi
chose spawn with `GitEnv::UNSET`, in any run.
Nor does a spec's git, or a child's, read your global or system git config: `GIT_CONFIG_GLOBAL` is a file with a made-up
`user.name` and `user.email` (`spec_helper.rb`), so a `core.hooksPath` of yours runs on no spec's commit. A spec that needs a
global config sets `GIT_CONFIG_GLOBAL` itself; a `.gitconfig` in a `HOME` of its own isn't read.
`SAMAGOTCHI_TAILSCALE_CLI` points at a file that does not exist (`spec_helper.rb`), so no spec reaches a real `tailscale`; a
`chi web --tunnel tailscale` spec writes a fake one and sets the variable.
No spec connects to your own chi web or model server: `spec/support/real_ports.rb` refuses a connect to port 4567 or 8000
(raw sockets too, which WebMock doesn't see) and fails the example that made it, by name, even when the code rescued the
refusal. It sees the rspec process and its forks, not a `bin/chi` a spec spawns; `SAMAGOTCHI_INTEGRATION=1` allows 8000.
`rake bundles:specs` runs without it (no `spec_helper`); the full suite runs the same specs with it.
No spec reaches a running kitty either (Panes opens tabs and pastes into windows): the spec config has no
`kitty.listen_on` and `spec_helper.rb` drops `SAMAGOTCHI_KITTY_LISTEN_ON`; a pane spec stubs `Config.get("kitty.*")`
with `spec/fixtures/desktop/fake_kitty` (`ls`, `launch`, `focus-window`, `send-text`, `send-key`), and a bundle's spec
writes them with `sandbox.config` and has its own copy of the fake. `spec_helper.rb` drops
`KITTY_WINDOW_ID` too, so an attached TUI a spec runs never marks the developer's kitty window (the `chi_session`
user var, [internals/panes.md](internals/panes.md)).

Goldens (`*_golden_spec.rb`, the prompt snapshots) hold no machine state, so they pass on any runner: no absolute
paths (replace them with placeholders), no PATH tools (the suite pins `rg` as found, `spec_helper.rb`; an example
that sets PATH to test the lookup is tagged `:real_rg`), no Ruby-version-dependent `inspect` (a Hash's or an
exception's text changes between Ruby versions: write the string yourself).

The whole-turn goldens (`spec/engine_turn_golden_spec.rb`, `spec/fixtures/turn_goldens/`) run a real
`Engine#run_turn` (its own KernelLoop, ChatLoop, ToolRunner, Gate and GuardrailWiring) over `FakeProviderServer` on
the native (llama.cpp `/completion`, Qwen tool calls), `api: openai` and `api: anthropic` wires: a turn of two tool
iterations (a muted `memory_read` and a `read`, then a `write` a config rule asks about, allowed through the question
flow), a `before_turn` hook switching the model (the request names the new model with the old one's sampling), and an
older chi's read-only participant's turn whose `read` and `write` the participant seat refuses (`ParticipantRefusal`). Each golden pins every request (the chi-set
headers, the body in its key order, the native prompt as text), the turn's events (keys sorted; the context-status
estimates and clock values masked), each `before_tool_call` payload, the approval asked and the session's messages.
System 1, the toolkit suggestion, the context judge, the recap and the warm-up are off by config, so the order is the
turn's own. The arch P3 refactors (TurnContext, turn stages, ToolSurface) keep them byte-identical: a phase that
changes one stops and asks. An intended change elsewhere: `UPDATE_PROMPTS=1 bundle exec rspec
spec/engine_turn_golden_spec.rb`, then read `git diff spec/fixtures/turn_goldens/`; a failure writes what the run got
to `tmp/turn_goldens/<golden>.actual` and names the `diff` to run. Changes to the turn path (engine, kernel loop, chat loop,
tool runner, gate, guardrail wiring, system prompt, tool declarations, registry) pick it in `script/affected-specs`.

The model-setting characterizations (`spec/engine_effective_model_characterization_spec.rb`,
`spec/engine_session_model_settings_characterization_spec.rb`, `spec/web/app_session_settings_characterization_spec.rb`
over `spec/fixtures/effective_model/` (its native rows have `<row>_chat.json` goldens on a chat host too), and `spec/model_setting_precedence_characterization_spec.rb`'s ladders over
`spec/fixtures/model_setting_precedence/`) pin the settings on the code as it was before the `ModelLookup` refactor
(`UPDATE_GOLDENS=1` regenerates them after an intended change only). They are retired after their refactor: the
next round folds the first three into one wiring example each in `effective_model_spec.rb`,
`session_model_settings_spec.rb` and `session_setting_spec.rb`, and the ladders the round after into the setting
modules' and `model_lookup_spec.rb`.

The sender rows (`ClientId::ROWS`) have three pins: `spec/client_id_characterization_spec.rb` (what every id chi
makes, a sample per prefix, nil, "" and unknown ids get from `human?`, `owner?`, `interactive?`, `wake_kind`, `origin`
and `Steer.source_for_client`: a row change shows up there), `spec/client_id_spec.rb` (every String constant of
`ClientId` has a row) and `spec/shared/labels_matrix.json` (a client case per row, both UIs' labels).

The session file goldens (`spec/session_file_goldens_spec.rb`, `spec/fixtures/session_goldens/`) pin the bytes `Session#save`
writes: every field away from its default, a new session, a newer chi's file, an old chi's file in a git repo, every key
present as `null`, the plain writers' raw values, a running turn's checkpoint and the scrub (the `*_in.json` files are
hand-written inputs, never regenerated); and the file each path that makes or rewrites a session writes (a fork, a
continue, a delegate child, a plain spawn, a Verify fresh child, a respawn; a resume and an archive leave the bytes as they were), with
`carry_matrix.json`, what each keeps of its source. They are pinned before Session's fields became one table and are kept
as the file format's pins, not retired: a diff is a change to every session file on disk, so only a commit that means to
change the format regenerates them (`UPDATE_GOLDENS=1 bundle exec rspec spec/session_file_goldens_spec.rb`).
They are written with `session.split_messages` off (its default), as is `spec/session_messages_spec.rb`'s pin: a split
change keeps those bytes identical. The split file's own shape (`messages_log` v1's keys and a generation's line form)
is pinned by `spec/session_messages_split_spec.rb` against `spec/fixtures/session_messages_log/`.

`UPDATE_GOLDENS=1` is the characterization specs' variable (the prompt and turn goldens above use `UPDATE_PROMPTS`):
the model-setting ones above, the session file goldens, claude-peer's goldens and the bundle-state corpus below. Regenerate only for an intended
change, then read the diff.

The bundle-state corpus (`spec/samagotchi/memory_bundle/file_state_corpus/`, `spec/fixtures/bundle_states/`) pins what
every bundle file state does under every command that reads or writes it. Each case in `memory_cases.yml` (a memory:
owned, edited, behind, missing, dropped, the user's own, another bundle's too…) and `asset_cases.yml` (a rule, the
plugin, a script, an older install's class-file hook) is written directly as a starting tree, in the 0.155 and the 0.149 record shape, and run
through install, `--force`, `--dry-run`, upgrade and its flags, chi update's plan, Remerge, the system bundle's restore,
uninstall and status. A cell holds only what a user or the next command sees (the bytes, the trash, base and checksum,
the mark, the summary's word, status's label, the warnings), never the Installer's result strings. `expect/*.yml` are
generated (`UPDATE_GOLDENS=1 bundle exec rspec spec/samagotchi/memory_bundle/file_state_corpus/`, which also writes
`tmp/bundle_states/review.<file>.txt`, every cell in words); a mismatch names the case, command and shape and writes
`tmp/bundle_states/<file>.yml.actual` to diff. A regeneration asserts nothing, so run the folder again without
`UPDATE_GOLDENS`: that run checks the new cells against `cases_spec.rb`, which holds what every regeneration keeps. No
user bytes (neither the bundle's text nor what the record vouches for, its checksum first) are changed or removed without
a copy in the trash first; the two record shapes give one answer except on a marked case (an allowlist entry needs a
note); and for every asset, chi update's plan lists as replaced exactly the files the upgrade copies to the trash. To stay
under 3 s, `upgrade_spec.rb` runs the 0.149 shape for marked cases only (`MARKED_ONLY_149`), where the shapes can differ. A regenerated cell is
reviewed: a refactor that turns the corpus red stops and asks, and only a commit that means to change a cell
regenerates, its changed cells read one by one; a cell that looks wrong today carries a `divergent:` tag and a note in
its case.

The web specs run in plain node. One that loads lit-html, itself or through a module it imports (`turn_block.js`,
`turn_html.js`, `card.js`, `copy.js`, `images.js`, `scope.js`, `command_view.js`, `diff_view.js`, `read_view.js`,
`question_cards.js`, `stream_handlers.js`, `stage_view.js`, `bubbles.js`, `cards_place.js`, the chips, `info_bar.js`, `info_bar_model.js`, `lists_view.js`, `context_chips.js`, `families_view.js`, `now_row.js`,
`chains.js`, `model_switch.js` (it imports chains.js), `working_set_view.js`, `working_set_rail.js`, `ws_markdown.js`, `unqueue.js`, `toasts.js`, `notice_links.js`, `start_page.js`, `start_settings.js`, `settings_panel.js`, `start_toolkit.js`, `session_actions.js`, `send_turn.js`, `composer_mount.js`, `dock_reserve.js`, `version_notices.js`, `owner_claim.js`, `owner_verify.js`, `running_now.js`, `running_wiring.js`,
`vendor/lit-html.js`) needs a DOM: `import "./dom_shim.js";` as its first import (happy-dom, a devDependency only,
never shipped; lit reads `document` as it loads). The shim's `markupOf(template)`,
`htmlOf(nodes)` and `canon(html)` compare markup without lit's marker comments; the DOM writes text with only `&`, `<`, `>`
escaped (a `"` in text stays `"`) and an attribute with `&` and `"` escaped. happy-dom 20 picks the wrong option of a `<select>` whose options lit inserted with
`?selected`: read the option marked `selected` (`option[selected]`), not `select.value`; the browser follows the mark.
A select bound with `.value` instead reads right in both, but lit sets it before the options exist on a first render
(draw the options alone first, then the value). Assert a kept node with `assert.ok(a === b)`: a failing
`assert.equal` on two DOM nodes inspects the whole DOM (huge output, can stall the run).

`npm test` runs every file in one process (`--test-isolation=none`; CI runs Node 26, Node 24 passes too): the files share
`globalThis`, the shim's one happy-dom window and every module's state: a global a spec sets (stage_view's
`ResizeObserver` stand-in) is there for the files after it, so set only harmless stand-ins and put anything else
back (`t.mock` restores itself). A test that sets off a module's timer (a flash, a highlight's end) fakes it
(`t.mock.timers.enable({ apis: ["setTimeout"] })`, then `tick`): a real one still pending after the last test keeps
node running until it fires (a 4 s one made the run 6 s for 2 s of work). `localStorage` and `sessionStorage` are
`storage_shim.js`'s in-memory ones, put in before any file (`--import`; dom_shim.js imports it too), never Node's own
(Node 26 defines a `localStorage` with no store): a spec clears the keys it sets. One file:
`node --import ./spec/web/public/storage_shim.js --test spec/web/public/NAME.test.js`.

A page test waits for the page, never for a time: `settled()` (`spec/web/public/live_page.js`) returns when none of the
page's frames is left to run. `viewer_boot.test.js` boots the whole page in processes of their own (`page_boot.js`,
0.8 s each): one boot per distinct viewer, shared by the tests that ask for it, two at once per core and 16 at most. A
new check there asks `boot(viewer)` and only reads the answer.

Where a composer line goes is decided twice, in Ruby (`ComposerRoute`, the attached terminal) and in the web
(`composer.js#routeComposerLine`). `spec/fixtures/composer_routes.json` holds the cases both answer: rspec
(`spec/composer_route_spec.rb`) and `npm test` (`spec/web/public/composer.test.js`) run every row. A change to
either router adds its row there; a row where a UI differs on purpose (or a found divergence) carries a `web`
override and a `note`. The Ruby side runs each row with every core command (a new one fails its
`CORE_ROUTES` check until listed there); a row's names that core lacks stand for plugin commands.

## Compatibility corpus

The compatibility readers check both the newest corpus at or below `Samagotchi::VERSION`
and the newest corpus below it, distinct and newest first, so pull requests exercise
the release users run today as well as the previous corpus. `spec/compat/readers_spec.rb`
reads those corpora through today's session, Bridge, CardStore, schedules and bundle-record readers, and the files
other chi versions write into a live session's folder: a queued input file, a
context note, a continue's intent (`continue.json`) and the stop marker (the
starting marker isn't recorded: a recorded one is always stale), a bundle's
install journal (`.bundles/compat/pending.json`), and the stores another chi
version shares: an interrupted continue's `move.json` (`ChildMove`), a
continue's `context/sessions/<id>/left.json`, stored approvals
(`guardrails/approvals.json`), and a participant's grant
(`web-grants/grants.json`) with its `participants.json` sidecar, and the chi
home (`home.json`). A corpus from
0.164.0 or before has none of those and skips them; a later one must hold them. 0.165.0's and 0.166.0's approvals were a list, which chi no longer reads: a spec there
checks that such a file is set aside. The corpus is always read from a copy, since a reader may rewrite or move what it reads.
A corpus after 0.168.0 also records every registered cross-version session store
(`SessionStores`): objective checks, tracks and proposal cards, delegates,
pending cards, reminders and parent overrides. The starting marker is the
documented stale-file exception.
A corpus after 0.201.0 also holds `compat-split` (`CompatSplit`): a session whose messages are in their own file
(`messages-c0ffee00.jsonl` beside `compat-split.json`, which names it in `messages_log`), converted with
`SessionMessages.split_file!` whatever the recording machine's `session.split_messages`; readers_spec loads its
messages, so the release after the one that ships the split reads what that one wrote (N reads N-1). The recorders
(`write_compat_corpus!`, `CompatWire.with_isolated_env`) pin `SAMAGOTCHI_SESSION_SPLIT_MESSAGES=false`, so the
ordinary session, drawn and prompt samples stay inline; `compat-split` and the normalized wire session are split.
A corpus after 0.192.0 also holds System 1's record (`guardrails/judgments.jsonl`: a rule whose one deny keeps it from
auto-allowing), its saved runs (`system_one/runs/`) and the context candidates' record (`context_candidates.jsonl`),
written by `CompatMachineStores` with fixture values only: a machine path in them stops the bump.
A corpus recorded after 0.165.0 also holds `wire/`: a worker's replies to `GET state`, `snapshot` (after a turn, and
mid-turn with a prompt queued behind it) and `tail`, each `{route, status, body}`, and the session file it saved
(converted from its normalized inline recording to a fixed JSONL generation),
plus `events.json`, the page's parsed `{type, data}` SSE replay from sequence 0, recorded from a real Engine and Bridge
(`script/release/compat_wire.rb`, `CompatWire`: a scripted kernel, read over the Bridge's HTTP with its secret).
`spec/compat/wire_readers_spec.rb` serves the replies as recorded through a `BridgeClient`
(an unrecorded route is an older worker's 404) to today's clients: chi web's show and its `?tail=1`, `?cards=1`,
`?timing=1` reads, the working set read, `BridgeClient#event_seq`, the attached terminal's `/stats` fallback and
`ctx.sessions.read`; like `readers_spec`, one example reads the newest previous release's (skipped while that has no
`wire/`), one a recording made now. `spec/web/public/compat_wire_parity.test.js` runs the recorded SSE events through
today's page handlers and compares the resulting history with the `messages` and `turn_drawings` from chi web's actual
show. `spec/compat/wire_readers_spec.rb` serves the recorded replies to today's `Web::SessionShow` and writes/checks
`spec/shared/compat_wire/recording.json` (current) and, when available, `previous.json` (the newest previous release
with events); `UPDATE_COMPAT_WIRE=1` rewrites them. `release:bump` runs that spec to refresh the fixtures; commit
`spec/shared/compat_wire/*.json` with the release. `spec/release/compat_wire_spec.rb` checks the recorder (what
`normalise` pins, and the two-recordings guard).
A corpus recorded after 0.192.0 also holds `wire/remote/`: what chi web answers `chi --remote` (`SessionAccess::Remote`),
one `{method, path, query, request, status, reply}` file per call (`/api/info`, resolve and its 400 `ambiguous_id`
and `head=1`, the brief show and its 404, summaries, wait prepare, wait and the 409 `busy`, `delete_plan`, peers,
a delete's 409 `tasks_running`), recorded by `script/release/compat_remote.rb` (`CompatRemote`: a real `Web::App`
in LAN mode over a fixed state folder `CompatRemote.with_state` writes, no worker; a worker start raises).
`spec/compat/remote_readers_spec.rb` checks both directions: today's `Remote` driven through the same calls
(`CompatRemote.drive`) on an older chi web's replies, served by request (method, path, sorted query and body; an
unrecorded one is the older chi web's 404), every value asserted so a parser's fallback fails; and each recorded
request sent to today's `Web::App`, which must answer the same status and keep every key path of the old reply with
its JSON type. Both skip while the newest previous corpus has none (0.192.0 and before); a third example runs both on a
recording made now. No golden fixture: a new answer field changes nothing. The JSON-type check sees only what the fixed state fills
in: a value that is null or an empty array there (`delete_plan`'s delegates and tasks lists, a show's or a summary
row's null fields) is not type-checked, so a field read from such a place needs a state that fills it. `CompatRemote`'s ids, times and state
are what both sides read, so change them only with a new release's corpus in mind.
A second example reads a corpus the writer records now, so a writer change that
today's readers can't read goes red before the release. `rake
release:bump[X.Y.Z]` writes `spec/compat/X.Y.Z/` using the current writers
(`ReleaseTools.write_compat_corpus!`); commit those small samples with the
release so the next version exercises N-1. The tree keeps the newest three releases' corpora
(`CompatCorpora::KEPT`): the bump deletes the older ones, which stay in git's history.

Compat shims (code kept only for another chi version's data or protocol) are
registered in `Compat::SHIMS` (`lib/samagotchi/compat.rb`): an id, the release
that added it, `remove_after` (nil: the owner hasn't dated it) and its files,
each Ruby one naming it in a comment (`compat shim <id>`). `spec/compat_spec.rb`
fails once `Samagotchi::VERSION` passes a shim's `remove_after`, naming it:
remove the shim, or move its date with the owner's OK. A new shim gets a row
when compatibility code is needed for a previous release.
Every `compat shim <id>` comment in `lib/`, `script/`, `bin/` and `spec/` (Ruby files and scripts; a comment wrapped
onto its next `#` line counts) must name a `SHIMS` row: `spec/compat_spec.rb` lists the unregistered ids with their
files.

A release that changes a file format holds both directions, or it doesn't merge: N reads what N-1 writes (a reader
kept as a `Compat::SHIMS` row, at least 14 days), and N-1 reads what N writes (an additive shape only, or a new file
name). There is no unshimmed format change. No spec checks the second direction (an N-1 worker reading the new shape
N's chi web or CLI wrote); review does.

`spec/worker_link_contract_spec.rb` pins what an older client drives a newer worker on, per `WorkerLink::PROTOCOL`: a
checked-in list of the sidecar keys a real Bridge writes (with their JSON type), its `Bridge::ROUTES` and its
`Bridge::FEATURES`. It is removal-only: extras pass, and a missing or retyped entry fails naming it. That is a protocol
bump with the owner's OK, never a deleted entry (docs/releasing.md, "Bumping WorkerLink::PROTOCOL"). It runs on every
PR, from constants and a Bridge started in process, with no corpus.

## Levels

Each level owns its own share; a detail is asserted once, at the lowest level that has it.

| Level | Ruby | Web | Owns |
|---|---|---|---|
| Unit | a class, its collaborators stubbed or passed in | `npm test` (node; happy-dom for lit) | the details and the variants: a message's text, each refusal, the edge cases |
| Functional | a component through its real seams in one process (an Engine on `test_backend`, a real Bridge, `Web::App` on Rack) | chi web's routes (`spec/web/`, Rack) | the component's happy path and its main negative paths, and the payload it hands the next layer |
| Process / e2e | a real `bin/chi`, worker or script (`run_chi`, a spawned process) | Playwright (`npm run e2e`) | one run per mechanism (the wiring a lower level can't see: a require, a spawn, a real browser), and a few whole journeys |

- **The variants are the units'.** A higher-level spec says which mechanism it is the one test of and where its
  variants live (`remote_attach_stream_spec.rb`, `steer_delivery_e2e_spec.rb`, `terminal_ui/attached_loop_bridge_spec.rb`).
- **One real chi per mechanism** (spec/support/chi_cli.rb): a file keeps one `run_chi` per mechanism and forks the
  rest (`fork_chi`). A script that runs chi (a bundle's `scripts/pair`) likewise: its mechanism on real chi, its
  variants on a fake one (`FakeChiContext`).
- **A spec that spawns per assertion gets a seam.** A unit spec that starts a process for every check (a `git`, a
  Ruby boot) passes the collaborator in or fakes it: a guardrails `Context` takes `git:`, so give it one `GitInfo`
  per example, as the wiring keeps one per turn.
- **e2e** is for real-browser behaviour (layout, focus, reload, two tabs), one happy path per Ruby↔web mechanism and
  a few journeys. Before adding a test, extend an existing journey's step; a variant goes to node, a Ruby↔web shape
  variant to a shared fixture (`spec/fixtures/composer_routes.json`). A journey names its stages with `test.step`
  (the report names the one that failed: web.spec.js's notifications). A turn test ends with
  `expectSameAfterReload` (spec/e2e/support/history_shape.js): the history's shape live, then after a reload, the
  same (live is the truth). Its allowlist is `history_shape.js ACCEPTED`, each entry with its reason; a test names
  the entries its scenario has (only deliberate ones are left). A drawn turn's variants are node's: the shared
  scenarios in `spec/shared/turn_drawings/` (written from `spec/support/turn_drawing_scenarios.rb`;
  `UPDATE_TURN_DRAWINGS=1 bundle exec rspec spec/bridge/turn_drawings_spec.rb spec/web/session_show_drawings_spec.rb`
  rewrites their lines and show after an intended change) feed `turn_drawing_parity.test.js`, which draws each one
  live (the real stream handlers and stage) and from its drawing and compares the shapes with no allow list.
  A turn cut mid-way while a card waits is `stage_cuts_parity.test.js`'s: the scenarios in `spec/shared/stage_cuts/`
  (written from `spec/support/stage_cut_scenarios.rb` by `spec/web/session_show_cuts_spec.rb`, which folds the events
  to each cut into a worker's snapshot and sends it through `Web::SessionShow`; `UPDATE_STAGE_CUTS=1` rewrites them)
  are drawn live to the cut (question cards included; a turn-end cut, which each scenario has, after the stage's
  hand-off: where a finished turn's questions land and the reply they keep) and reloaded from the cut's show, and the stage (`stageShape`:
  its cards, the docked ones, the lead-in bubbles, the card in front, the one that shows and the pager, the fold) and
  the history compared; a known difference is listed in its `EXPECTED`, by scenario, cut and field (one gone fails
  too; one today: `checkin_approval/turn end`, where a reload can't tell when a card stopped asking), and on both pages `stage_waiting.js`'s cards agree with the slots, one docked card showing. `STAGE_CUTS_DEBUG=1` prints each cut's differences. The cuts also
  feed `card_registry.test.js` (every cut: its events against its show seeded and replayed) and
  `reload_check.test.js` (the turn-end cuts: the opt-in reload check, live against the read, says same). Both
  harnesses build their page with `spec/web/public/live_page.js`. The stage's drift check (the
  registry against the slots: no entry without its waiting card, no waiting card without its entry) is the tests' own:
  `stage_cuts_parity.test.js` runs it after every live event and at each cut, and `stage.spec.js` at each test's end
  (`test.use({ stageCheck: true })`, a fixture in `spec/e2e/support/fixtures.js`, reading the registry off
  `#turnStage.chiWaiting()`). The data-vs-node cross-check (`card_kinds.js warnDiffers`) warns "stage: waiting …":
  `spec/web/public/waiting_warnings.js` (`failOnWaitingWarnings`, called by `stage_view.test.js` and
  `stage_cuts_parity.test.js`; under `npm test`'s one process it covers the files loaded after them too) fails a test
  that warned, and the e2e's stage check fails on such a console warning too.
  `spec/shared/turn_ranges.json` (`UPDATE_TURN_RANGES=1 bundle exec rspec spec/bridge/turn_ranges_spec.rb`) pins
  `Bridge::TurnRanges`' turns, their record pairing, the items as the show stamps them and each turn's drawing end;
  timing.test.js checks `turnGroups` (stamps only) against it. Each scenario's
  fixture also holds `synth`, the show drawn from `TurnDrawings::Synth`'s lines (written by
  `spec/bridge/turn_drawings_synth_spec.rb`, which also compares each synth line with the live one minus
  `Synth::LOSSES`); the parity test's synth arm draws it against live, each scenario naming the losses that change its
  shape (`SYNTH_LOSSES_OF`). Rewrite the fixtures in this order after an intended change, each spec merging its own
  keys: `UPDATE_TURN_DRAWINGS=1` over `spec/bridge/turn_drawings_spec.rb`, then `spec/web/session_show_drawings_spec.rb`,
  then `spec/bridge/turn_drawings_synth_spec.rb`; `UPDATE_TURN_RANGES=1` over `spec/bridge/turn_ranges_spec.rb`. A
  node test of a reloaded history feeds drawn input as the show sends it: `spec/web/public/drawn_history.js` stamps
  its items into turns and gives each a minimal drawing (not the synthesizer: what a real drawing holds is the
  fixtures'). The
  `lan` project's chi web is on the LAN only
  when the machine has a private IPv4: without one its LAN tests skip and the participant journey runs on
  loopback.

## Waiting and time

A spec waits *for* something and never sleeps to wait: a fixed pause is too short on a loaded runner (a parallel
run, CI) and too long on a fast one. The contract a new spec follows:

1. **Never `sleep` to wait.** Wait for the condition: `wait_for("what") { condition }`, or
   `eventually { expect(…) }` for a value. A `sleep` that *is* the behaviour (slowness, holding a connection,
   separating mtimes) carries `# sleep-ok: why` on its line or the line above (for a call over several lines, its
   first line). A bounded best-effort `wait_until`
   whose timeout is fine ("at most 0.5 s, fine to cut short") carries `# wait-ok: why`; it must not become
   `wait_for`, which would raise where the code moves on. A `Timeout.timeout` is a wait too (use `pop!`, `join!` or
   `wait_for`); one that only guards a call that returns by itself against a hang carries `# timeout-ok: why`.
2. **Time logic takes seams.** Intervals, graces and deadlines in lib take `clock:` / `sleeper:` / `interval:`
   constructor arguments, and the unit spec moves the clock itself (`SessionAccess::Remote` is the model;
   `IdleScheduler.new(interval:)`). Real time is used only in one smoke example per class. Two sessions or inbox
   files that must sort apart get distinct times, not a pause: `Session.new_session(now:)`, `Session#save(now:)` and
   `SessionInbox.write_input` / `write_note` / `write_output(now:)` take `now: next_stamp` (spec/support/stamps.rb:
   a millisecond later on each call, starting a second in the past).
   An example at a threshold's edge (a TTL, a grace) passes one `now:` to both sides and never reads `Time.now`
   twice for it: a second boundary crossed between the reads moves the edge (`ModelProfile.model_warning(now:)`).
3. **What a spec starts, it stops and waits for** before teardown: `join!(thread, what)`, `with_task_dir { … }`
   (spec/support/task_dirs.rb: a tasks' folder of its own, its tasks stopped and their exit-status recorders joined
   with `TaskRuntime.quiesce!`), a `stop` that joins (`IdleScheduler#stop`), `stop_session_hubs` before removing a
   `Web::SessionHub`'s state dir (spec/support/session_hubs.rb: its retention sweep thread writes there). Never only
   `Thread#kill`. The suite reports, without failing, the threads an example leaves running: `spec_helper`'s outermost
   `around` (spec/support/thread_leftovers.rb) writes one line per such example, its threads keyed by name or
   creation site, to `tmp/thread_leftovers<TEST_ENV_NUMBER>.log` (cleared when the suite starts; Ruby's and gems'
   own threads left out), and `script/affected-specs --run` sums them into a `timing:` hint
   ([internals/threads.md](internals/threads.md#in-specs)).
4. **"Nothing happens" is shown by counting passes** (the worker's loop rounds, spec/support/worker_loop_rounds.rb;
   a class's ticks), not by a pause.
5. **A wall-clock bound** only as "not the full N s", with at least 5× headroom measured on the slow (x86) laptop.
   Write it `be < time_bound(3, below: 5)`: the bound scaled like a helper's deadline, and kept under the unscaled
   deadline it tells apart from (here a 5 s read timeout), so the check still fails on the full wait at any scale. A
   cost bound with nothing to tell apart from ("no quadratic blow-up") takes no `below:`.

The helpers are the bundle test kit's (`Samagotchi::Testing::Waiting`, [plugins.md](plugins.md#testing-a-bundle-experimental)),
so core and bundle specs share one copy; `SpecWaiting` (spec/support/waiting.rb) includes them in every example
group and also answers them as module calls (`SpecWaiting.pop!`, for a stubbed lib thread):

- `wait_for(what, timeout: 5, interval: 0.01, seen: nil) { … }` returns the block's first truthy value, or raises
  `Waiting::TimedOut`. `seen:` (a callable) shows what the condition last saw, since a falsy block value tells
  nothing.
- `join!(thread, what, timeout: 5)` and `pop!(queue, what, timeout: 5)`: `Thread#join` and `Queue#pop` with the
  same deadline and message. A gate a stubbed lib thread waits on takes `timeout: 30`: it only ends a hang.
- `wait_until(timeout:) { … }` returns the block's last value (falsy at the deadline): for a value the example
  checks after, or a `wait-ok` wait.
- `time_bound(seconds, below: nil)`: a wall-clock upper bound, scaled and kept under `below:` (rule 5).
- `eventually(timeout: 5) { expect(…) }` (spec only) retries until the expectations hold, then re-raises the last
  failure prefixed `still failing after 5 s:`, so the matcher's own expected/got is in the message.
- `gone_soon?(pid, group: false, timeout: 2)` (spec only): "stopped" after a stop returned, a pid (or with
  `group: true` its group) gone within 2 s. Never an immediate `kill(0)`: a stopped process can answer it for a
  moment (on Linux a dying process drops its `flock` before it is reaped, and `Leftovers.stop_group` returns on the
  log's release).

One formatter builds the failure text of `wait_for`, `join!` (which adds "to finish") and `pop!`:

```
timed out after 5 s waiting for task 20261023-0a1b to end
timed out after 10.0 s (5 s × SPEC_TIME_SCALE 2) waiting for task 20261023-0a1b to end; last saw: "running"
```

**`SPEC_TIME_SCALE`** (default 1, at least 1; ci.yml's `rspec` jobs, bundle-specs.yml and the nightly `rspec-macos` set 2) multiplies
every helper deadline, explicit `timeout:` values included: a positive wait only gets more headroom, and a passing
run is no slower. Set it locally to reproduce a CI timing (`SPEC_TIME_SCALE=2 bundle exec rspec FILE`). It does not
scale the lib's own timeouts a spec passes in (`wait: 0.05`, `grace: 0.1`): those are the code's deadlines, and a
flaky one gets a `clock:` seam instead. A helper's own spec pins the scale (stub `Waiting.time_scale`). Keep
explicit helper timeouts at 30 or below: 60 s on CI, under the per-example limit.

Every example also runs under a 120 s limit (`spec_helper`'s `around`; `integration`, `macos_build`, `warmup` and
`recap` examples are exempt), so a hang fails its example instead of the run. `SPEC_EXAMPLE_TIMEOUT=N` changes the
limit, `0` turns it off (a debugger session). The limit is not scaled.

**The cops.** `Samagotchi/SpecSleep` (an untagged `sleep` in a spec) and `Samagotchi/SilentWait` (a `wait_until`
whose value is dropped, an example's last line included, `expect(wait_until { … }).to be(true)`, an untagged
`Timeout.timeout`, or a statement `thread.join(N)`, whose N is unscaled and whose nil is dropped: use `join!`) live in `rubocop/` and run in `rake lint`, so CI fails on them. RSpec counts `wait_for`,
`eventually`, `join!` and `pop!` as an example's expectation (`RSpec/NoExpectationExample`), so a wait can be an
example's last line. What the cops can't see, `script/affected-specs` hints at (`timing:`, below).
One lib cop sits beside them: `Samagotchi/SilentRescue` (a `rescue` of StandardError whose body is only a literal,
`nil`, `[]`…: use `Degrade`, or tag a right silence `# degrade-ok: why`; docs/internals/engine.md, Degrading). The
files that had such rescues when it came are excluded in `.rubocop.yml`: that list only shrinks. Beside it is
`Samagotchi/RawThread` (a `Thread.new` in core lib: use `BackgroundThread.start`, or tag a thread that ends inside its
method `# thread-ok: why`; [internals/threads.md](internals/threads.md)), which excludes no core file.
`Samagotchi/BothKeyRead` flags `x[:k] || x["k"]` in lib: read the key type the hash has, or tag one that really comes
both ways `# both-keys: who writes which` (a session's messages have symbol keys; [sessions.md](sessions.md), `messages`).

### File size

`Samagotchi/FileSize` counts lines as `wc -l` does, including blank and comment lines. Ruby files have a `Max` of
1000; `.rubocop.yml`'s `Caps` list gives existing larger files their measured size plus 50 when the cap came. Split
instead of raising a cap, and ratchet it down when its file shrinks. Specs are not covered yet.

### Flakes

When `parallel_rspec` fails in CI's `rspec` job or the nightly macOS one, the next step (`script/rerun_failures.rb`) reruns
only the failed examples, once, with plain `rspec`. It reads their ids from `tmp/parallel_failures.log`
(`.rspec_parallel`'s `FailuresLogger`) and writes the job summary: **Flaky: passed on rerun** or **Failed twice**,
with the example ids, the Ruby version and the job. It skips the rerun when no ids were logged (a load error) or more
than 20 failed (a real breakage). The job fails either way: a flake is a bug to fix, not a pass. `bundle-specs.yml`
does the same after `rake bundles:specs`: that run writes `tmp/bundle_failures.log` with `FailuresLogger`'s rerun
lines, and the rerun (`--rspec`) runs on the bundle test kit alone, as the specs ran. An old log is removed before
each run, so it cannot supply ids to a later failure.

The e2e jobs are the one exception: under `CI` Playwright retries a failed test once (`retries` in
`spec/e2e/playwright.config.js`; a local `npm run e2e` has none). A test that passes on its retry passes the job,
so a flake no longer costs a rerun, but it is not hidden: `spec/e2e/support/flaky_summary.js` lists each
one in the job summary under **Flaky: passed on retry** (project, file, title, line) with its shard, and the job uploads the
Playwright report with the failed try's trace (`playwright-report-<shard>`). Treat it as an rspec flake: a bug to fix. A test that fails both
tries fails the job, and after 10 such tests (`maxFailures`, CI only; a flake doesn't count) that shard
stops, so a broad break still reports within the job's 15 minutes.

Every flake is classified into one of the four patterns, each with its own fix:

1. **A settle sleep**: the spec paused for "long enough". Wait for the condition (`wait_for`, `eventually`).
2. **A live loop racing the spec's own drive of it** (a worker loop, a scheduler tick the spec also calls). Count
   passes, or stop the loop before driving it by hand.
3. **Teardown before background work stops**: a thread, task or process still running when the example's `after`
   removes its folder. Stop it and wait for it (`join!`, `with_task_dir`, a joining `stop`).
4. **A lib deadline on the real clock** (`wait: 0.05`, `grace: 0.1`) too short on a loaded runner. Give the class a
   `clock:` / `sleeper:` seam and move the clock in the spec.

A second flake of the same pattern at a new site means that pattern needs a seam in lib there (for example an `on_*:`
callback the spec can wait on), not another local fix in the spec.

### Talking to a real Bridge

A session's Bridge answers only a request that names its secret (`X-Chi-Bridge`, from the worker's `bridge.json`;
see [internals/bridge.md](internals/bridge.md)). A spec that writes its own request to a real Bridge (`Net::HTTP`, a raw
socket) names it too: `include BridgeAuth` (spec/support/bridge_auth.rb, required by the spec that needs it) gives
`bridge_auth(session_dir_or_sidecar)`, the header as a Hash, and `bridge_auth_line(...)` for a raw request; or read
`port` and `secret` from the sidecar in one go, as `WorkerLink.client` does. A client made with `BridgeClient.new`
takes `secret:` (nil for a fake Bridge that doesn't check it). A spec that builds a Bridge passes the Engine's parts
with `include BridgeParts` (spec/support/bridge_parts.rb): `Bridge.new(engine: engine, **bridge_parts(engine), …)`.

### Support files

`spec/spec_helper.rb` loads the suite-wide helpers (marked *helper*: every example group gets them); a spec that needs
any other file requires it, so a spec file run alone still finds its requires. Each file's header says more.

| File | What it gives |
|---|---|
| `bounded_capture.rb` | `BoundedCapture.capture3`: `Open3.capture3` with a deadline, in its own process group killed on expiry |
| `bridge_auth.rb` | `BridgeAuth`: the Bridge secret's header for a hand-written request (above) |
| `bridge_parts.rb` | `BridgeParts`: `bridge_parts(engine)`, a real Engine's event log, turn state, question desk and steer cut for `Bridge.new`; `idle_engine_parts`, real idle ones for the Worker specs' `instance_double(Samagotchi::Engine, …)` only |
| `chi_cli.rb` | *helper*: `run_chi` (bin/chi in a child process), `fork_chi` (in a fork: no Ruby boot), `isolated_chi_env`, `write_chat_host` (a config.yml whose host is a `FakeProviderServer` on `api: openai`) |
| `effective_model_configs.rb` | `EffectiveModelConfigs`: one config.yml holding every host the effective-model characterization pins, and its goldens |
| `env.rb` | *helper*: `with_env` sets ENV for a block and puts it back (nil unsets) |
| `failing_saves.rb` | shared context "failing session saves": `Session#save` raising ENOSPC while `saves_fail`, and the worker's `save_failed` records |
| `fake_chat_adapter.rb` | `FakeChatAdapter`: an `LLM::OpenAIChat` stand-in answering `#chat` with queued steps (`#enqueue` adds more), recording each request (`#message_text`, `#tool_names`) |
| `fake_chi_context.rb` | `FakeChiContext`: a fake `chi context add/show/push/rm/ls` for the peer bundles' `scripts/pair` variants, logging each call |
| `fake_executables.rb` | `FakeExecutables`: fake commands (`gh`, `git`) for a spec's PATH, symlinks to one launcher (macOS's first-exec check is paid once) |
| `fake_provider_server.rb` | `FakeProviderServer`: an in-process HTTP provider replaying spec/fixtures/providers, recording requests; `#answer`, `#enqueue_chat` and `.chat_events` make `/v1/chat/completions` replies |
| `fake_tailscale.rb` | A fake `tailscale` for `Web::Tunnel::Tailscale` (status, serve, lock from JSON files; argv.log) |
| `git_repo.rb` | *helper*: `git_repo`, a temp folder with `git init`, removed after the example |
| `lock_holder.rb` | *helper*: `spawn_lock_holder(session_dir)`, a stand-in worker process holding a session's owner lock, which says so on a pipe |
| `hook_payload_values.rb` | *suite-wide*: `SpecHookValues` checks every hook event an example fires against `Hooks::Payloads::VALUES` and fails the example that fired a wrong value, also where the fire site rescues errors. A child process's events aren't seen |
| `integration_server.rb` | *helper*: the live model server `:integration` examples use, from `SAMAGOTCHI_INTEGRATION_*` ([Integration specs](#integration-specs)) |
| `kill_at.rb` | Loaded first (`ruby -r`) by a worker a spec starts: with `KILL_AT="Class#method@N"` the process kills itself as that call begins ([The log as a witness](#the-log-as-a-witness)) |
| `log_witness.rb` | `LogWitness`: the rules a real worker's debug log keeps, also over a kill ([The log as a witness](#the-log-as-a-witness)) |
| `mcp_bundle.rb` | The shipped mcp bundle's path and the fake MCP server its specs start (`MCP_FAKE_COMMAND`, no RubyGems) |
| `model_setting_ladders.rb` | shared context "model setting ladders": per setting a config, env and CLI with every layer set, peeled top down (`peel`), against `spec/fixtures/model_setting_precedence/` |
| `no_console.rb` | Loaded first (`ruby -r`) by spawned bin/chi children: `IO.console` is nil, so output never wraps at a terminal's width |
| `real_ports.rb` | `SpecRealPorts`: a connect to port 4567 or 8000 is refused and fails its example (loaded by `spec_helper`) |
| `recording_surface.rb` | `RecordingSurface`: a `TerminalUI::Surface` that records commits and slots instead of drawing |
| `remote_backend.rb` | `RemoteBackend`: `SessionAccess::Remote` against chi web's Rack app in this process (no socket, LAN token gate) |
| `reply_wait_looks.rb` | `ReplyWaitLooks`: counts a `ReplyWait`'s polls, so a step waits for the looks instead of a delay |
| `saved_messages.rb` | *helper*: `saved_messages(id, state_dir:)`, the conversation a session's file holds as chi reads it back (`SessionMessages.read`, string keys): ask it rather than parse `<id>.json` for `"messages"` |
| `session_hubs.rb` | `stop_session_hubs`: stops every `Web::SessionHub` the example built (joining its sweep thread) before a teardown removes the state dir; a config-level after stops any left over |
| `stamps.rb` | *helper*: `next_stamp`, distinct ordered times for the lib's `now:` seams; the pinned history clock |
| `task_dirs.rb` | `with_task_dir`: a tasks' folder of its own, every task stopped and its recorders joined after |
| `test_backend.rb` | `TestBackend`. For real turns: `chat_engine(adapter)` (an Engine on an `api: openai` host answered by a `FakeChatAdapter`), `chat_registry(adapter)` (that host, for a TerminalUI's `host_registry:`) and `server_registry(server)` (a host on a `FakeProviderServer`, the real adapter). For an Engine or a loop that asks no model: `test_backend` (an `LLM::ModelBackend`; stub its `#complete`), `test_engine(backend, client: …)` (an Engine whose turns run on it) and `run_on(engine, backend)` (one already built), `engine_tool_host(engine)`, `test_tool_host` (a `ToolHost`; its options are its `ToolHost::Services` fields), `attach_services` (swap some of a tool host's services), `test_chat_loop(tool_host, adapter: …)`, `run_context`, `tool_kctx`, `test_client` |
| `test_kernel.rb` | `TestKernel`: `test_kernel`, a real `KernelLoop` over a `test_tool_host`, for the native loop's own specs; loads `test_backend.rb` |
| `thinking_off.rb` | shared context "thinking off": `SAMAGOTCHI_THINKING_LEVEL=off` for the example |
| `thread_leftovers.rb` | *suite-wide*: `SpecThreadLeftovers`, the report of the threads each example leaves running (`spec_helper`'s outermost `around`; [internals/threads.md](internals/threads.md#in-specs)) |
| `virtual_terminal.rb` | `VirtualTerminal`: just enough VT100 to check what a Screen leaves on the terminal |
| `waiting.rb` | *helper*: `SpecWaiting` (`wait_for`, `wait_until`, `join!`, `pop!`, …), the test kit's helpers ([Waiting and time](#waiting-and-time)) |
| `web_push_receiver.rb` | `WebPushReceiver`: a device's key pair and auth secret, decrypting what chi web pushed (RFC 8291) |
| `web_server.rb` | `WebServer`: chi web's `Web::App` served for real on a free port in a thread, for specs a Rack mock can't serve |
| `worker_links.rb` | `WorkerLinks`: `live_link(sidecar)` / `none_link`, the `WorkerLink` outcomes a stub of `WorkerLink.resolve` / `.await` (or chi web's `#worker_link`) returns |
| `worker_loop_rounds.rb` | `WorkerLoopRounds`: counts a worker's idle loop passes, for "nothing happens" checks |

### The log as a witness

`spec/worker_crash_e2e_spec.rb` kills, stops and restarts real workers in the middle of a turn, on a fake model server.
Each example checks the conversation on disk, then chi's own debug log with `LogWitness.new(path, killed: [pid])`
(spec/support/log_witness.rb): every turn, question, command, message and worker that began has its end, and a worker
the test killed has its repair in the next one's records. Both checks are needed: a message can be lost with a clean log.

- An example names the rules it proves (`it "…", proves: %i[turn_ends one_turn]`), and one that had nothing to check
  fails it. So a renamed event doesn't pass quietly.
- The event names and id fields in its rules (`turn_started turn_id= enqueued_id=`, `dead_question_dropped id=`…) are a
  contract inside this repo, no promise to users: whoever renames one changes the helper in the same commit. A new way
  for a turn, a question, a message or a worker to end needs its line there.
- Kill only while the model's answer is held, a question is open, or the wait for the whole expected conversation has
  passed (`expect_conversation`). "Idle on disk" is also true between two queued turns, and a save is on disk a moment
  before its `save_shape` record.
- For a kill at an exact point, let the worker kill itself: `start_and_kill_at("Samagotchi::TurnCheckpoint#begin_turn@2")`
  (spec/support/kill_at.rb, loaded by `ruby -r`) as that call begins. Name a method that is called only there.

## Bundle specs: the test kit

A shipped bundle's plugin is tested through the bundle test kit (`samagotchi/testing`,
[plugins.md](plugins.md#testing-a-bundle-experimental)): `load_bundle(File.expand_path("..", __dir__), settings: …)`
loads the folder the spec is in through chi's own loaders, registries, `ctx` and guardrail Gate, with the session, the
hook helpers and `ctx.sessions` recorded. No fake `chi` or `ctx`: what the kit can't express is a kit change (with a
kit spec), not a local fake.
`shipped_bundle("check-in")` loads the copy inside the chi that runs the test: for core's specs only, because a bundle
tested against another chi must not test that chi's copy.

These specs live **next to the bundle**, in `lib/samagotchi/bundles/<name>/spec/` (their fixtures in its
`spec/fixtures/`), and require only `samagotchi/testing/rspec` (tagged `:bundle` by their path): no `spec_helper`, no
`spec/support`, as an external bundle's specs would run. `rake bundles:specs` runs them that way in several
processes (`parallel_rspec` with `rspec --options /dev/null -r samagotchi/testing/rspec`, plus a guard that fails
if `spec_helper` was loaded). CI does it nightly and at a release (`bundle-specs.yml`), not on a push; the full suite
runs them too, under `spec_helper`, given both roots (plain `rspec` runs `spec/` only: `.rspec` holds no `--pattern`, which would make `rspec FILE` run everything).
They are never shipped: the gem and an install leave `spec/` out, and the release
tools' version check ignores a bundle's `spec/` (a spec-only change needs no bump). A spec that needs whole turns
(install → Engine → `run_turn`) lives there too: `start_session(dir)` runs them with the model's answers written by the
test. Only what the kit can't reach (chi web, a worker) stays in `spec/samagotchi/plugin/<name>_bundle_spec.rb`.

The kit's own specs, in `spec/samagotchi/testing/`, keep it and the bundles honest:

- `spec/samagotchi/testing/contract_spec.rb`: the kit sets every `Plugin::Host` and `Hooks::Runtime` member,
  `Testing::Sessions` has `Plugin::Sessions`' methods and parameters, and each `ctx` helper lands in its recorder. A
  member added to the Host fails it until the kit has it.
- `spec/samagotchi/testing/shipped_bundles_spec.rb`: each shipped bundle with a plugin registers the same
  commands, tools, hooks, inits, toolkits and sources loaded by the kit as installed and loaded by chi
  (`Testing::Install`).
- `spec/samagotchi/bundle_command/check_spec.rb`: `chi bundle check` passes every shipped bundle with no errors (one
  example per bundle), so a shipped bundle that wouldn't install or load cleanly for a user fails here too. Run it
  by hand on one with `ruby -Ilib bin/chi bundle check lib/samagotchi/bundles/NAME`.
- `spec/samagotchi/testing/boundary_spec.rb`, the boundary lint: each bundle's Ruby (plugin, scripts, specs)
  reaches chi only through `Samagotchi::Testing::Boundary::ALLOWED` (the "Stable for bundles" list) and that
  bundle's `Boundary::EXCEPTIONS` entry, each with why. A new internal reference fails it, and so does an exception
  no longer used. Fix the reference (the kit or a stable API), or add the exception with its why.
- `spec/samagotchi/testing/bundle_worktrees_spec.rb`: each shipped bundle whose code uses its data dir has a spec with
  `sandbox.worktrees` (a repository with two linked worktrees and a plain folder), or a reason listed there.
- `spec/core_names_no_bundle_spec.rb`, the other direction: core's code (`lib/`, `bin/chi`) names no shipped bundle, but in
  the files it lists, each with why. A new name fails it, and so does a listed file that no longer has one.

### The contract suite

The four specs above and `spec/samagotchi/plugin/api_surface_spec.rb` (below) hold the plugin API and the bundles to
each other. `script/affected-specs` always picks them (about 10 s together) for a change to:

- a file behind the plugin API: `API_FILES` in `script/affected_specs/picker.rb`, and that file itself;
- any file of a shipped bundle;
- docs/hooks.md, whose event table must name every event key, and `spec/fixtures/plugin_api_surface.txt`.

`API_FILES` is written by hand. `boundary_spec.rb` fails when a file behind a stable name, or behind a class that
`chi bundle check` knows, is not in it: add the file there. `version.rb` is left out on purpose, because every release
changes it.

### The plugin API list

`spec/fixtures/plugin_api_surface.txt` lists the plugin API, one fact per line: calls, arguments, keywords, event keys,
manifest keys, the other names a bundle may use, and what a page script calls (`page.…`) with the fields of what it gets
back. It is generated from the classes, and `api_surface_spec.rb` fails
when the two differ: it prints the added (`+`) and removed (`-`) lines. To change the API on purpose:

1. Change the code, the docs and the CHANGELOG as for any API change, and name a new call or keyword in the `# Unreleased` comment
   of `Plugin::Api::SINCE` (a manifest key: `BundleManifest::SINCE`). `api_since_spec.rb` fails on a name of the list that has no
   release there; its own list holds the names that are as old as the one they stand under, and doesn't grow.
2. Run `UPDATE_PROMPTS=1 bundle exec rspec spec/samagotchi/plugin/api_surface_spec.rb` and commit the file with the change.
3. The reviewer reads the file's diff. A `-` line, or a line that gains `required` or `sometimes`, can break a bundle:
   see "How a stable name goes away" in [plugins.md](plugins.md#stable-for-bundles).

A public method that is chi's own goes in `INTERNAL` in `spec/support/api_surface.rb`; without that it counts as API. A
new object behind `ctx` goes in `ApiCalls::MEMBERS`, which `chi bundle check` reads too. A new read of a page's
`runtime` goes in `PageCalls::MEMBERS`: one entry for the read and one for each class it returns. `name:` is what the
call returns, `"name[]":` a row of a list, `"name{}":` what its block gets as its first argument; its `SINCE` key starts
with `page.runtime.`. On a merge conflict run the
command again, never merge the file by hand. After merging two API changes run the spec even without a conflict.

## Guardrail cases corpus

`spec/fixtures/guardrails/cases.jsonl` holds one labelled tool call per line, run by
`spec/guardrails/cases_corpus_spec.rb` against a fixed rule set (`spec/fixtures/guardrails/rules.yml`) or the
shipped guardrails bundle's rules. A case:

- `id` (required, unique, kebab-case), `tool` (required: `execute`, `task_create`, `write`, `edit` or `read`),
  `command` (a shell tool) or `path` (a file tool), `cwd` (optional: the call's `cwd:`, relative to the spec's
  temp repo), `expect` (required), `rule` (a rule id), `rules` (optional: `fixture`, the default, or
  `guardrails-bundle`), `source` (required: where the case came from: `heredoc-fp`, `heredoc-bypass`,
  `chi-answer-piped`) and `note` (optional: why the label is what it is).
- `expect` is one of two kinds: `match` / `no_match` say whether rule `rule` matches the call (`Rule#matches?`),
  and `allow` / `ask` / `deny` the whole rule set's decision (`Rules#check`, not the Gate's core checks); with
  `rule` given, an ask or deny must also be decided by that rule.

Add a case with every guardrail false positive or miss you fix, under the `source` it came from. Never relabel
a case to make a spec pass: a case that goes red means the code is wrong. The spec also keeps the corpus
well formed (unique ids, known keys and labels, a rule that exists in its set).

## While you work: affected specs

```sh
script/affected-specs                 # the specs for this branch's change, best first
script/affected-specs --run           # runs them and the page tests: the required run, while working and before committing
script/affected-specs --why           # with the reason for each pick; --all: no cap; --cap N: at most N name picks
script/affected-specs A..B            # another range (A...B: from their merge-base); a single REV: vs the working tree
script/affected-specs --audit FILE    # the failing spec files FILE names: picked, beyond the cap, or missed
script/spec-map show SPEC             # what a spec file executes, by the spec map
script/spec-map show FILE#name        # which spec files execute a method (to read a miss)
```

`script/affected-specs` answers from two sources. The **spec map** (`tmp/spec_map.json` in the main checkout, one per
clone, read by every worktree, never committed) is what the last `script/spec-map record` saw: which lib, bin and
script methods each spec file ran, in the rspec runner and in every Ruby process it started (a recorder that
`record` puts in `RUBYOPT`). The **name matches** are the specs named after the changed files and the rules below.

With a map, each changed Ruby code file outside the bundles gets a verdict. Both sides of the change are judged: the
base's changed lines against the base's source, the new lines against the new source. A code line is one Prism's
lexer has a token on, comments and line ends aside, so every line of a heredoc is code.
- **answered**: every changed code line is inside a method the map knows. The picks are the spec files that ran
  those methods (`executes Schedules#late? (lib/samagotchi/schedules.rb)`); a deleted method is answered by its old
  name.
- **whole file**: a changed code line outside every method, a method the map lacks (a new one, the target side of a
  move), a method that ran while the spec files loaded, a deleted file. The picks are the spec files that ran any
  method of the file.
- **nothing**: only comments and blank lines changed. **unknown**: the map has no method of the file (a new file,
  constants only, a script that is not Ruby).

The map's **floor** is the methods at least 98% of the spec files run (spec_helper's hooks: `Log.reset!`,
`Paths.state_home`…). They say nothing about who depends on them: a whole file leaves them out of its callers, and a
changed floor method picks none (`--why` says so; the full run covers it).

The list: the changed specs, the specs that execute the change (those named after a changed file first, then the
cheapest recorded first), the picks of the rules marked `always` (the class-cycle ratchet, the load budgets (the test kit's, core without chi web),
and the cheap specs that read every lib file as text, including `spec/events_drift_spec.rb`), then the name matches
as without a map, the first `--cap` (16) of them. Only the name matches are capped. One summary line on stderr says
what the answer rests on; paste it into your report:

```
affected-specs: map 938e60df3 (2026-12-05, 12 behind this base): 3 files answered, 1 whole file
(lib/samagotchi/config.rb: code outside a method changed), 0 unknown; 31 spec files execute the change, 9 more by
name; about 40 s recorded
```

It says how far the map's commit is from the code (`behind`, `ahead`, or `at a commit this clone lacks`), a map
recorded red or on a dirty tree, a changed method whose executing specs differed between two recordings of one
commit (`volatile`: its users can be missed, the full run is the check), and picks above half of the suite's
recorded time. Without a map the output is the name matches alone: the first `--cap` of them, then the `always`
picks beyond it; `--why` and `--run` add `no spec map
(script/spec-map record makes one): name matches only`. `--map FILE` reads another map, `--no-map` none (a spec that
runs the script passes one of them).

**`--run`** is the whole required run but for `npm run lint` and `npm run e2e`, which a hint asks for. It runs the list
with `bundle exec rspec`. Above 15 recorded seconds the list's best 15 seconds go first in one rspec and the rest starts
at the same time with `bundle exec parallel_rspec`; the first batch's output is printed first, then the rest's, so an
early break shows before the later output. The first batch counts as one process: the rest gets one fewer worker than
`--jobs N` (one per two cores, 8 at most; 36 cores, a wide merge: 4 82 s, 8 54 s, 12 44 s; not 12, since several
checkouts run theirs at once). With `--jobs 1` the two batches stay sequential to keep that cap. Ctrl-C stops both
batches and their process groups. `--format progress` leaves `tmp/parallel_runtime_rspec.log` and
`tmp/parallel_failures.log` as the last full run left them. Beside the specs it
runs the page tests, all of them (`npm test`, 15 s: picking some is not worth its rules), when the change has one of
`PAGE_FILES` (`script/affected_specs/picker.rb`): the page's files, the page tests' own, the shared cases and fixtures,
the Bridge's files. A page test that reads another file of the repo adds it there (`page_files_spec.rb` finds it). Only
red page tests show their output. The last line says how it ended; paste it too:

```
affected-specs: green: 47 spec files, all page tests (3962)
affected-specs: RED: page tests failed, see above (ran 47 spec files, all page tests (3962))
```

A green `--run` also gives the clone's map a row for each spec file it ran that has none (a new spec), and writes the
row of a changed spec again when a `--run` wrote it. Several worktrees do this to one map: under a lock
(`tmp/spec_map.json.lock`), the file replaced whole, so a crash leaves the old one. Such a row only adds picks: a new
method of a file the map knows stays unknown (a change to it still picks the whole file). The next recording replaces
them all; with `--map` or `--no-map` nothing is written.

What the map cannot see (the name matches and the rules stand beside it for these):
- **Bundle plugin code**: `Plugin::Loader` module_evals a bundle's files, and Coverage tracks required and loaded
  files only. A change in a bundle picks by the bundle tier.
- **A child started without `RUBYOPT`** (or with `unsetenv_others`) does not record: `scaffold_spec.rb` (`chi bundle
  new/check/test`), `spec/support/lock_holder.rb`, `shipped_history_spec.rb`, `note_command_spec.rb`,
  `send_command_spec.rb`, `affected_specs/cli_spec.rb`. Their rows miss what the child ran.
- **One recording is one run order**: a method reached through a per-process cache is credited to the spec file that
  fills it first. `volatile` names the methods where two recordings of one commit differed.
- **Methods only**: a file's top-level code and constants are invisible. A change outside a method gets the whole
  file, which names the specs that called a method of it: all of a widely run file's callers (`session.rb`), few for
  a file that is mostly top level (`bin/chi`) or constants. A spec that reads a file as text has no row for it (the
  `always` rules).
- **A spec that reads the whole repo (a folder, or a doc) as text** must be in an `always` rule whose match covers
  what it reads: `spec/affected_specs/tree_readers_spec.rb` finds such specs (`TreeReaders`) and fails for one no
  rule covers, saying what to add (a commented exception list for the rest). It finds a `**` path, a doc's name, and a
  glob over the shipped bundles (`lib/samagotchi/bundles/*/manifest.yml`, a `File.join` on `SHIPPED_DIR` or on a name
  bound to a repo path), but not `Dir.children`: add the rule for such a spec yourself.

The name matches: the specs the change touched, the specs named after the
files it changed (`lib/samagotchi/foo/bar.rb` → `spec/foo/bar_spec.rb`, `bar_*_spec.rb`…;
`lib/samagotchi/foo/bar/baz.rb` → `spec/foo/bar_baz_spec.rb`), the specs that read
docs or source as text (its `RULES`: add one when a full run catches what the names and the map missed; `always: true` keeps a cheap
one's picks past the cap) and the golden of a changed
file's layer (any `foo/*.rb` → `spec/foo_golden_spec.rb` when there is one; `turn_flow.rb` and `turn_note.rb`, whose
words the attached TUI prints, pick its `event_renderer` and `attached_loop` specs by a rule; `memory_bundle/*.rb`,
`bundle_command.rb`, `memory_paths.rb`, `model_overlay.rb` and the corpus's fixtures pick the bundle-state corpus). Changes to `tool_declarations.rb` and `system_prompt.rb` also pick the
effective-model, request, prompt-snapshot and full system-prompt goldens because they hash the request's prompt and
tools. Changes under `lib/samagotchi/worker/*.rb` also pick `spec/worker_spec.rb`, `spec/worker_*_spec.rb`,
`spec/web/app_session_settings_characterization_spec.rb` and `spec/require_cycle_spec.rb`. Then come the other name
matches (a spec named after several changed files first, e.g. `engine_toolkit_spec.rb` for `engine.rb` and
`toolkit.rb`; then one beside the file, so `plugin/context.rb` picks `spec/samagotchi/plugin/*context*` before
`spec/guardrails/context_spec.rb`), then the specs that name a method the change touches (the innermost `def` around a
changed line, read with Prism; one `git grep` for up to 12 names; names under 4 characters, `initialize`, `to_s`,
`call`… and `Object`'s or `Enumerable`'s methods skip; one that names the changed file's class too comes first), then
the specs that name a changed file's class, then the specs that name only the method (often another class's
`deliver`, which would crowd the class's own specs past the cap). The method tier
needs Prism 1.0 or later: Ruby 3.4+ ships it, a 3.3 install has it only beside rubocop or minitest 6; below that it is
skipped, which `--why` says. A method named in too many specs to list (a hub) gets a line under `--why` only. The default range is the merge-base with main (or origin/main) plus uncommitted and untracked files.
The Ruby specs go to stdout; the page tests' line (`page tests: all of them, npm test`), "web changed: also run npm run e2e" (with `npm run lint` too when a frontend module changed) and a
hint for a hub class (named in too many specs to list) go to stderr, and so do the `timing:` hints, from the lines a
changed spec adds (`git diff -U0` against the base; an untracked spec, all its lines): a `Thread.new`, `.start`,
`spawn` or `fork` with no `join!`, `wait_for`, `with_task_dir` or `Process.wait` added in the same file, and a
sub-second `be < 0.x` bound ([Waiting and time](#waiting-and-time), rules 3 and 5). Nothing printed means nothing
matched. After a `--run`, one more `timing:` hint sums the leftover-thread logs the run wrote (the examples that left
threads running, the biggest groups; rule 3); `--run` deletes the old logs first.

## When the full suite runs

`script/spec-map record [-n N]` is the full suite (`spec` and the bundles' own specs, through `bundle exec
parallel_rspec`) that also writes the map; on the Studio it takes as long as a plain run. It runs one process per
core, 24 at most (`script/spec_processes.rb`, also for `rake release:check`; measured on 36 cores, 12 of them fast: 16
processes 109 and 106 s, 24 101 and 92 s, 36 126 and 112 s); `-n N` wins, then `PARALLEL_TEST_PROCESSORS`. The spec
files are spread by the seconds the clone's spec map recorded, in every worktree (`affected-specs --run` too); a plain
`parallel_rspec` in a new worktree has no times and spreads by file size, which is slower (at 16: 144 s against 109
and 106 s). A red run still writes the map, stamped with its failures; an interrupted run, or one that lost a runner,
writes nothing. A second recording of the same commit, both clean and green, fills `volatile`. Builders run
`script/affected-specs --run`; the full run is the coordinator's call:
- an ff merge of a branch whose `--run` was green on that tree: nothing more;
- after a rebase onto a moved main, or several merges: `script/affected-specs OLD_MAIN..HEAD --run` on the result
  (the specs that execute either side's changes);
- a map far behind, a summary dominated by whole files of hub classes, a volatile method, a change everything
  depends on (`Gemfile`, `Gemfile.lock`, the gemspec, `spec/spec_helper.rb`, `.rspec`, `.rspec_parallel`: a hint
  says so), a release: `script/spec-map record`;
- a failure a full run or CI finds that the picks missed: `script/affected-specs RANGE --audit
  tmp/parallel_failures.log` (or a pasted CI log), then the fix by kind: a text reader gets a rule, a recorder gap a
  recorder fix, a stale map a recording.

CI on main is the last border; it never records. Each push to main gets its own run at once, beside the runs of
earlier pushes (a pull request's new push cancels its older run). A push and a pull request run core's specs only
(`spec`, the bundle contract specs in it included). The bundles' own specs run in `.github/workflows/bundle-specs.yml`:
nightly on main (02:43 UTC, on Linux), at a release on the tagged commit, and by hand
(`gh workflow run bundle-specs.yml --ref BRANCH`). The macOS suite doesn't run on a push either:
`.github/workflows/macos.yml` (`rspec-macos`, the steps of `rspec` on `macos-latest`, over both spec roots) runs once
a night on main (03:17 UTC) and by hand (`gh workflow run macos.yml`), because GitHub's macOS runners were often not
handed out and a push's run went red with no test run. A release doesn't wait for it when `rake release:check` ran on a Mac (docs/releasing.md, runbook step 1).

## Worktrees

Each fix or feature gets its own worktree next to the main checkout:

```sh
script/worktree NAME [-b BRANCH]   # ../samagotchi-NAME off main, branch NAME unless -b; prints the path
```

It runs `git worktree add ../samagotchi-NAME -b BRANCH main`, then `npm ci --prefer-offline` in it, so
`npm test` and `npm run e2e` work there right away (Ruby gems and Playwright's browsers are shared: nothing else
to install). It refuses when the folder or the branch already exists.

## The desktop helper's build specs

`SAMAGOTCHI_MACOS_BUILD=1 bundle exec rspec lib/samagotchi/bundles/desktop/spec` also compiles the macOS helper (`:macos_build`, needs the
Command Line Tools) and runs `ChiHelper` against a fake kitty and, when a `tmux` is on PATH, a real one (private
`-L` servers under a temp `TMUX_TMPDIR`, killed after), and its `--sessions`, `--send-plan` and `--broadcast` seams
against a fake chi (a `/bin/sh` script as the launch file's argv). Without the variable they are filtered out (CI's runs), and
`script/affected-specs` doesn't pick them for a Swift change: run them by hand after editing
`lib/samagotchi/bundles/desktop/scripts/`.

## Integration specs

Examples tagged `:integration` (`spec/integration/`, the "with LLM access" part of `spec/hooks/integration_spec.rb`)
run turns against a live model server. They are filtered out unless `SAMAGOTCHI_INTEGRATION=1` is set (a file of
them run alone prints "All examples were filtered out"; `--tag integration` without the variable selects them, and
they skip), and they need the server and the model it serves:

| Variable | Meaning | Default |
| --- | --- | --- |
| `SAMAGOTCHI_INTEGRATION` | `1` runs them | off |
| `SAMAGOTCHI_INTEGRATION_HOST` | model server host | `localhost` |
| `SAMAGOTCHI_INTEGRATION_PORT` | model server port | `8080` |
| `SAMAGOTCHI_INTEGRATION_MODEL` | the served model id | none: the examples skip |
| `SAMAGOTCHI_INTEGRATION_API` | `openai` for the chat loop (`hosts.<name>.api`) | none: the native loop |

They run under a config built from these variables alone (`default.model`, `server.host`/`port`, and one
`hosts.integration` entry; `spec/support/integration_server.rb`), never your `~/.config/samagotchi/config.yml`: no
aliases, memories, hooks, guardrails or other hosts of yours. Sessions and logs go to the suite's temp state folder.

Run them one at a time (plain `rspec`, not `parallel_rspec`): each example is a real model turn, and the server may be
shared.

```sh
SAMAGOTCHI_INTEGRATION=1 \
SAMAGOTCHI_INTEGRATION_HOST=192.0.2.10 SAMAGOTCHI_INTEGRATION_PORT=8081 \
SAMAGOTCHI_INTEGRATION_MODEL=org/Model-GGUF:Q4_K_M \
bundle exec rspec --tag integration spec/integration spec/hooks/integration_spec.rb spec/integration_config_spec.rb
```

A run takes one to four minutes against a 35B MoE model on llama.cpp (25 examples). `ECONNREFUSED` means the server is down. The
examples assert what the model did (the tool it called, the file it edited), not its wording, but they still depend on
a model that follows tool instructions: a small model may fail some of them.

## The llm_context replay benchmark

`ruby script/llm_context_bench.rb SESSIONS_DIR` replays stored sessions offline and scores the LLM context
strategies (freed tokens, wrongly forgotten outputs, one-step re-reads, re-prefilled tokens; for `forget_outputs` a
model's answers to chi's offer, with its call rate and notes). It is opt-in: the suite
runs its code only on small synthetic sessions, never on yours. See
[internals/llm-context-bench.md](internals/llm-context-bench.md). `script/llm_context_live.rb` runs chi itself on
real tasks under each strategy (needs a model; costs tokens): [internals/llm-context-live.md](internals/llm-context-live.md).

## The stage perf probe

`script/stage-perf-probe` (`PROBE_MACHINE=<label>` names the machine; `--keep` leaves its folder, `--headed` shows
the browser, `--reload-check` turns `web.reload_check` on: `reload:compare` times the check's compare, `reload:posted`
the hand-off to its post, and the posted counts are printed) times the web page's stage on a big session: `script/stage_perf_probe/session.rb` writes 300 finished
turns with 60 plugin cards and 40 answered questions through chi's own writers (TurnAccumulator's drawings, CardStore,
`Session#save`; CardStore keeps its cap of 20, the rest are in the drawings), then `probe.js` opens it in chi web
(the e2e fake model, isolated `HOME` and `XDG_*` under `tmp/stage-probe-*`) at `/?stage_probe=1` (`stage_probe.js`:
the flag is kept for the tab in sessionStorage, `chi_stage_probe`, so a reload or a hash jump keeps it;
`?stage_probe=0` drops it; `<body data-stage-probe="1">` works too, for that page only), runs one turn that asks a question and an approval, reloads while the question waits and answers
both. It prints JSON: `stage:refresh` n/p50/p95/max (ms), the session's open (the hash to the last answer drawn),
tap→settled per card, reload→card drawn, the JS heap after a GC before the open, after it and after the turn, and the
cards as data (`card_registry.js`): `cards:apply` per card event, `cards:seed` per read, and the registry's entries and
JSON bytes after the open and after the turn (`globalThis.chiCardRegistry`, only while probing). Its
`session.drawn` counts what the open drew: all 300 answers and 60 cards, but only the answered questions CardStore
still lists (8: its cap keeps the newest 20 cards and questions together, and a finished turn's question is drawn from
that list alone). Bounded:
the session within 60 s, the browser run within 180 s, cut at 300 s; it stops only what it started (chi web and the
fake by their handles, the worker through chi web's stop route) and says when anything still names its folder. Not
part of any suite. On an iPhone: open the page once with `?stage_probe=1` (the Home Screen app: in Safari Web
Inspector's console, `location.search = "?stage_probe=1"`), run a turn, then `chiStageProbe.report()` there.

## The model notes report

`ruby script/model_notes_report.rb` reads a sessions folder (`--sessions DIR`, else chi's own) and groups the
sessions by model and by the model notes their prompt carried (the session file's `prompt_notes`, as
`name@digest`; `none` without notes, or in a file from before they were recorded). For each session and group it
prints the numbers a model note is meant to move: the place of the first edit (an `edit` or `write` call) and of the
first commit (an `execute` call that runs `git [options] commit`) among the tool calls, commits per 100 steps (model
requests), `execute` calls with a bare `&`, the longest run of calls with no edit, and what the session needed from
outside: Continues (the step-limit Continues: the turns in its `analytics.json` marked `resumed: true`, the mark a
file written after 2026-10-11 carries; a file from 2026-10-09 on has `continue: true` only, which a reminder's and a
wake's turn carry too, and that is counted instead, record by record in a file that spans both; an older file has neither, and its turns with no prompt of their
own are counted), steers (lines that reached a
running turn from the user, `chi send` or a parent, and a Continue's text), follow-up prompts and plugin nudges. A
group has the medians of the places and runs, commits per 100 steps pooled and the counts summed. `--help` defines
each column; `--model GLOB`, `--since DATE` and `--min-steps N` filter, `--json` gives JSON. It reads only and prints
no session text (ids, model names, note names and digests, dates, numbers), and the suite runs it only on small
synthetic sessions. It is how a note is judged on and off (`chi --mute model_notes_<name>`) for the same kind of
task: see [memory.md](memory.md) ("Model notes").

## The phone Shortcut tool

`script/phone-shortcut build` writes the steps of [thin-clients.md](thin-clients.md) ("iOS Shortcut recipe") as a
Shortcut file, checks them and signs the file with macOS' `shortcuts sign`, in its default mode only. `--name NAME`,
`--new-toolkit NAME` (the toolkit a New session gets), `--typed` (typed messages and shown answers, for a test at a
desk), `--out DIR` (else `tmp/phone-shortcut`, which git ignores). It opens, imports and runs nothing, and reads no
config or token of chi's: the file asks for the address and the token when it is opened. A signed file holds the
signer's Apple ID data, so it isn't one to share. Without `shortcuts` (Linux) only the unsigned file is written.

`script/phone_shortcut/` has the steps (`recipe.rb`), their format (`builder.rb`), the check before each write
(`check.rb`) and a simulator (`simulator.rb`) that `spec/script/phone_shortcut_spec.rb` runs against a real chi web
with a fake model. The same spec holds the steps and the recipe together: change both. The simulator follows our
reading of the steps, not Apple's: after a change to an action's format, try the file in Shortcuts itself.

One such difference: **If** … **is** on a value out of a dictionary stopped the Shortcut with an error. It was found
by running Apple's own action (`WFConditionalAction` of the private WorkflowKit framework, loaded in a small
sandboxed Objective-C program) on our values: a value with no type has no **is** (`missingOperator`), and typed as
Text it compares right. So the builder types these values, and the check and the simulator refuse one that isn't.

## Dependency check

`bundle exec rake deps:check` says what our dependencies did since the last check; `rake "deps:check[json]"` gives
the same as JSON. It reads only and always exits 0: it informs (a tech-debt audit round runs it first, and its NEW
lines go into that round's follow-ups), it doesn't gate, and CI doesn't run it. Three sections:

- **Engines:** each `hosts:` entry of your config.yml on a loopback or private address (an IP, `localhost`, a
  single-label name or `.local`/`.lan`/`.internal`/`.home.arpa`; a public API is never probed) gets `/props`
  (`build_info`: llama.cpp) and `/status` (`identity` and `chat_template`: Splash), 2 s each. A host that doesn't
  answer prints "down, skipped"; one that is neither is left out. Each line carries the newest upstream release
  (GitHub, no auth) with its URL, for a model to read the notes: llama.cpp's newest `b<N>` tag and how many builds
  behind the host is, Splash's newest release.
- **Ruby gems:** `bundle outdated`, cut to our direct dependencies: the Gemfile's gems and the gemspec's runtime gems,
  each with its requirement. Then the known holes of every gem in `Gemfile.lock` by severity, from
  [OSV](https://osv.dev) (no account; it is sent gem names and versions only).
- **npm:** `npm outdated` (direct) and `npm audit`'s advisories by severity.

A section that can't be read (offline, a GitHub rate limit) says why and the others go on. What a run saw goes to
`$XDG_STATE_HOME/samagotchi/deps-check.json` (`~/.local/state/...`; `DEPS_CHECK_STATE` overrides it), outside the
repo since the engines are this machine's; the next run prints `NEW` on each line that changed since (the first run:
all), NEW lines first in each section.

**The Splash version** isn't in Splash's `/status`, so you record it: read `splash --version` on the engine host,
then `rake "deps:splash_version[1.3.2]"` (every Splash host) or `rake "deps:splash_version[host:port,1.3.2]"`. It is
kept with the build id `/status` shows (`identity.cache.build_id`); when that changes, the check asks you to confirm
the version and record it again. This step goes once a Splash release carries its version in `/status`.

The code is `script/deps/deps_check.rb`; its spec stubs every request and command (`spec/deps_check_spec.rb`).

`script/dead-code` (a tech-debt audit round runs it too) lists the methods defined under lib/ that nothing in the repo
names (Prism; `be_foo`/`have_foo` count for `foo?`/`has_foo?`), as `path:line name [notes]` with a count; a note says
what may explain a row (a doc, a name built at run time, a framework hook). Advisory: it always exits 0, CI doesn't
run it. Its spec is `spec/script/dead_code_spec.rb`.

## The load check

`script/load-check` reads every file under `lib/samagotchi/` (the shipped bundles under
`lib/samagotchi/bundles/` apart) and `bin/chi` with Prism and **never loads them**, then checks three rules:

1. **call-time reference** — a constant a method body names is defined in the file or reached by its
   `require`/`require_relative`/`autoload` lines, transitively (a `require` inside a method counts here only);
2. **load-time reference** — a constant evaluated while the file loads (a superclass, `include`/`extend`/
   `prepend`, a class body) comes from a file required above that line, and a require cycle does not
   guarantee it;
3. **autoload** — an `autoload` may name a constant defined in one file; one that names a namespace
   reopened in several files is a finding. A dynamically named autoload is reported unread, since its name
   cannot be checked.

A name that resolves to nothing of chi's (a stdlib or gem constant) is out of scope, and lexical scope is
mimicked: a bare `Log` inside `module Samagotchi` is `Samagotchi::Log`. Each line is
`RULE file:line Constant — why`; the summary counts findings per rule, per `lib/samagotchi/<dir or file>`,
and the files scanned. Report mode exits 0; `--strict` exits 1 when findings remain, and `rake lint` (so
CI) runs `--strict`: the tree reports none. Its spec is `spec/script/load_check_spec.rb`.

**Reading a finding.** `1 lib/samagotchi/engine/models.rb:63 Samagotchi::Log — no require or autoload here
reaches lib/samagotchi/log.rb, which defines it` says that a method in `models.rb` names `Log` and that the
file works today only because someone else required `log.rb` first. The fix is the require the line names,
at the top of the file (`require_relative "../log"`): a require only adds what the file already gets through
its loaders, so the processes' loaded files don't change (`spec/require_cycle_spec.rb`'s budgets say if they
do). Prefer an existing door when there is one: `LLM::ChatLoop` is `llm/backend.rb`'s autoload, so a file
naming it requires `llm/backend`. When the file is needed only on one path a thin process never takes,
require it inside that method (a method-body require satisfies rule 1). When the require would close a cycle
(the defining file requires this one: a part naming its host's constants), the finding goes in the
allow-list. A rule 2 finding is a load-order bug and is fixed, not allow-listed. A rule 3 finding is fixed
by pointing the autoload at the namespace's base file, or allow-listed when that file requires every file
that reopens the namespace and nothing else does (then firing the autoload loads it whole).

**The allow-list.** `script/load_check/allow.yml` (`--allow FILE` reads another): each entry matches on
`rule`, `file` and `constant`, with `*` and `[A-Z]` globs, and says why in `reason`. Its entries are of
four kinds: a part naming its host's value constants (`Samagotchi::Engine::[A-Z][A-Z_]*` in
`engine/*.rb`: the host requires the part, so a require back is a cycle; the glob leaves classes a part
names from elsewhere checked), one-off host pairs (`ToolRun` in `tool_response.rb`), the namespace
autoloads that load whole (`SessionManager`, `Objectives`, `Config`, `Schedules`), and `Plugin::Http`'s (its base file
loads the reopening file only inside a method, and that file requires the base file first). The summary counts the entries that
matched and those that match nothing: delete a stale one.

**The thin client load budgets.** `spec/require_cycle_spec.rb` loads the attached TUI's files
(`terminal_ui/attach_launcher`, `attached_loop`) and chi web's (`web/app`) in a fresh ruby and fails when either
task files and transcripts are `TaskFiles` and `TaskTranscript`. A require that breaks a budget is a sign the
reader wants one of those, not the class.

## The partial-use probes

A tech-debt audit round also runs `script/partial-use`, which reads the same files with the same Prism scan and
never loads them, and looks for two smells that hint an abstraction wants splitting:

- **`script/partial-use doors`** — a narrow door that drags a subtree. For every load-time `require` A → B, `added`
  is the files B brings to A that A would not reach without that edge (B itself counted), and `names` the names A
  takes from what B pulls in: the constants A names that are defined there, and the methods A calls on them. Ranked
  by `added`, then by the fewest names. `--min-files` (1) drops the doors that add nothing, `--entry FILE` walks one
  client's closure only (`bin/chi`, `lib/samagotchi/web/app.rb`), `--limit` (20) caps the rows. A reader under
  `lib/samagotchi/testing/` is a spec helper, not a product path, so its doors are left out unless
  `--include-testing` asks for them.
- **`script/partial-use wide`** — a wide class each client barely uses. Every namespace with at least `--min-public`
  (15) public `def`s counts (`def self.x` and `module_function` are public; `attr_accessor` and `define_method` are
  not read). Each file that names it, the files defining it apart, is a client, with `share` the public method names
  it calls on it directly (`Const.m`) and `any` the same names called on any receiver in that file. A class used
  through an object scores 0 in `share` by construction, so the ranking is by the smallest `any` share, then by the
  widest class. `--min-clients` (2) drops a namespace only one file names, since one client is not a split worth
  making, and the engine's own top-level `Samagotchi` module is not reported: its "public methods" are the whole
  engine.

Matching is by name, never by execution, so every number is an upper bound: a row is a lead for a human to read, not
a finding. Like `script/dead-code` it is a report, always exits 0, and CI does not run it. Its spec is
`spec/script/partial_use_spec.rb`.

## When a bundle may leave

Some shipped bundles live in their own repos now: `bundles.lock.yml` lists them, and this repo holds a copy of each. The
others are treated as if they lived outside too. `script/bundle-readiness` prints one row per bundle that says how far
each is from leaving; `script/bundle-readiness NAME` adds the files and changes behind the numbers. A bundle that has
left still has a row, with a verdict as if it had not. The script reads git, `Testing::Boundary::EXCEPTIONS` and the
source as text, and runs no spec. A bundle may leave when:

1. no change on main needed a new chi (added `requires_chi_next` to its manifest) for **2 weeks**;
2. it has no boundary exception, in its code or its specs;
3. no core file names it, and no core spec loads it;
4. it is not in the `core` profile, and no chi command needs it (`chi bundle try`: guardrails and cost-cap; `chi share`:
   participants);
5. a person has read the changes it shares with core (the script lists them, `API` marks those with a file of the plugin
   API: `API_FILES` in `script/affected_specs/picker.rb`) and found no core change that forced a bundle change without a
   release that warned first.

The script checks 1 to 4, and its "may leave, once its changes are read" leaves 5 to you. "May" is not "should": a
bundle marked `(quiet)` had no change in 6 weeks, so it passes easily and gains nothing by leaving. The scan misses a
name built from parts or written in CSS, and rule 1 misses a marker somebody forgot. Where a bundle's name is also a word
of core's own (`mcp`, `ruby`), `script/bundle_readiness/names.rb` lists the files that mean the other thing. Like
`script/dead-code` it is a report, no gate, and CI does not run it. Its spec is `spec/script/bundle_readiness_spec.rb`.

How a bundle moves:

1. Give it a repo that follows [bundle-authoring-repo.md](bundle-authoring-repo.md), with a version above the one here, and tag it.
2. In a chi checkout with git's `core.fileMode=true` and no `core.autocrlf` (else the copy's modes or line ends differ
   from the pin), run `bundle exec rake 'bundles:pull[NAME,vX.Y.Z,https://...]'`.
3. Read the diff of its folder and `bundles.lock.yml`, run `script/affected-specs --run`, and commit both.
4. From then on it changes only in its repo: tag a new version there and pull it, without the address.
5. `rake bundles:check` (CI runs it) and `spec/release/bundle_lock_spec.rb` fail when the copy differs from its pin; RuboCop skips the copy.
