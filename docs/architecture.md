# Samagotchi Architecture

A compact visual overview of the current architecture, then the core API in prose
(see [Core and UI](#core-and-ui)).

## System map

```
            bin/chi (CLI entry point)                        bin/chi web
                       │                                          │
  ┌────────────────────┴────────────────────┐    ┌───────────────┴────────────────┐
  │                TerminalUI               │    │        Web::App (Rack)         │  ← browser UI
  │  interactive: AttachLauncher +          │    │  session hub · /api/events     │
  │    AttachedLoop, no Engine              │    │  /api/* · reads session files  │
  │  --non-interactive: its own Engine      │    └───────────────┬────────────────┘
  └────────────────────┬────────────────────┘                    │ App#relay, bridge_get,
                       │ BridgeClient (SSE + HTTP)               │ /stream proxy
                       └────────────────────┬────────────────────┘
                                            ▼
                      ┌─────────────────────┴─────────────────────┐
                      │ Worker (one process per session) + Bridge │ ← forked/spawned by
                      │ input queue · idle exit · owner.lock      │   SessionManager
                      └─────────────────────┬─────────────────────┘
                                            │ builds, runs turns
                      ┌─────────────────────┴─────────────────────┐
                      │            Engine (core logic)            │
                      │  system prompt · memory injection         │
                      │  tool declarations · session lifecycle    │
                      │  model↔tool loop — `run_turn`             │
                      └─────────────────────┬─────────────────────┘
                                            │
        ┌───────────────────────────────────┴──────────────────────────┐
        │                                   │                          │
  ┌─────┴──────┐                  ┌─────────┴──────────┐      ┌────────┴─────────┐
  │ KernelLoop │◀──── drives ────▶│     Model API      │      │     Session      │
  │ / ChatLoop │                  │  (LLM HTTP call)   │      │ (state, history) │
  └─────┬──────┘                  └────────────────────┘      └──────────────────┘
        │
        │ run_turn events (turn_started, turn_completed,
        │ turn_canceled, raw KernelLoop events)
        ▼
  ┌──────────────────────────────────────────────────────────────────────────────────┐
  │                                      Tools                                       │
  │  execute · read · edit · write · memory_read/write · web_fetch ·                 │
  │  task_create/get/list/stop/wait · delegate · delegate_result · ask_user_question │
  │  register_reminder/cancel_reminder/list_reminders · send_note · list_sessions ·  │
  │  context_read · forget_outputs · find_tools · call_tool (+ bundle plugin tools)  │
  │  offered by Tools::Registry (Builtins + bundles), filtered by the toolkit        │
  └──────────────────────────────────────────────────────────────────────────────────┘
        │
        ▼
  ┌──────────────────────────────────────────────────────────────────────────────────┐
  │                                   Persistence                                    │
  │   Project:  ~/.config/samagotchi/memories/projects/<repo>_<hash>/ (per project)  │
  │   System:   ~/.config/samagotchi/memories/                                       │
  └──────────────────────────────────────────────────────────────────────────────────┘
```

## The two-layer split

```
TerminalUI  ──  delegates  ──▶  Engine
(one-shot host)                 (pure logic, no terminal)
        ▲                                  │
        └────────── on_event: ◀────────────┘
             (turn_started, turn_completed,
              turn_canceled, raw KernelLoop events)
```

- **`Engine`** (`lib/samagotchi/engine.rb`) owns *all* agent logic and knows nothing
  about the terminal ([internals/engine.md](internals/engine.md)).
- **`TerminalUI`** (`lib/samagotchi/terminal_ui.rb`) is the one-shot host: `chi -p TEXT
  --non-interactive` (with `--resume ID` or `chi scratch` too) runs that one turn in this
  process, its answer alone on stdout, and delegates all core work to its `Engine`. Every
  interactive terminal is the attached one (`TerminalUI::AttachLauncher`, `AttachedLoop`).
- The `on_event:` seam on `run_turn` exposes raw `KernelLoop` events plus the
  higher-level turn events, so any new UI can render without terminal coupling.
- **`ComposerRoute`** (`lib/samagotchi/composer_route.rb`) decides where a line typed at
  the attached terminal's prompt goes (`AttachedLoop::Composer#submit`): `/cut TEXT` / `/queue TEXT`, a terminal's own word, a session
  command, a typo, a prompt. Each UI keeps what it does with the route. The web's
  `composer.js#routeComposerLine` decides the same; `spec/fixtures/composer_routes.json`
  holds the cases both answer (see [testing.md](testing.md)).

## Request / turn flow

```
bin/chi ─▶ TerminalUI ─▶ Engine#run_turn ─▶ KernelLoop / ChatLoop ──┬─▶ Model API (LLM)
        (builds)          │                                         └─▶ Tool call(s) ─▶ Tool
                          │                                              │
                          └── on_event: ─▶ render update ────────────────┘
                                    (turn started / completed / canceled)
```

That is a `--non-interactive` one-shot; interactive, the session's `Worker` calls `Engine#run_turn` and the
terminal renders the events it gets over the Bridge.

## Layers at a glance

| Layer | Class(es) | Responsibility |
|-------|-----------|----------------|
| Core | `Samagotchi::Engine` | System prompt, memory injection, tool declarations, session lifecycle, model↔tool loop (`run_turn`). No terminal coupling. |
| UI | `Samagotchi::TerminalUI`, `TerminalUI::AttachLauncher` / `AttachedLoop` | `TerminalUI`: the `--non-interactive` one-shot host, its own `Engine`. The attached TUI (every interactive `chi`): a client of the session worker's Bridge, no `Engine`. |
| Model loops | `KernelLoop` (via `LLM::NativeBackend`), `LLM::ChatLoop` | The model↔tool loop: raw prompt, or a chat API (OpenAI chat, Anthropic Messages), chosen per host (see below). |
| Turn | `TurnContext`, `TurnState`, `Engine::Turn` | One turn's frozen `TurnContext` (id, session, origin, author, participant mode, controller, folders, git facts, settings, model key/name and the tool surface (`Tools::ToolSurface`) from `generate`): built by `Engine#begin_turn`, published with the running flag by `TurnState` (the only way another thread reads the running turn: `Engine#turn_context` / `#last_turn_context`), handed explicitly down the tool path (`ModelBackend#complete(context:)`, `ToolRunner#run`, `Guardrails::Gate#evaluate`, `ToolHost#dispatch_tool_call`). `Engine::Turn` keeps only the lifecycle state ([internals/engine.md](internals/engine.md), "Turn and TurnContext"). The turn stages (`TurnStages::ToolkitSuggestion`, `TurnStages::ContextJudge`, `TurnStages::Objectives`, `TurnStages::Warmup`, `TurnStages::VerifyAnchors`, `lib/samagotchi/turn_stages/`): the steps that keep state across the turn, built from the Engine-lifetime objects and called by name from the turn's skeleton with the values of the call (a `SystemOne::Recorder`, the sessions dir), not callbacks into the Engine (internals/engine.md, "Turn stages"). |
| Adapters | `Samagotchi::Client`, `LLM::OpenAIChat`, `LLM::AnthropicMessages`, `LLM::HTTP` | Raw-prompt servers, the OpenAI chat API, Anthropic's Messages API, and the HTTP they share. |
| Tools | `lib/samagotchi/tools/*`, `tool_found.rb` (`ToolFound`: plugin-reported tool findings) | Execute, read, edit, write, memory, task_*, web_fetch, delegate/delegate_result, ask_user_question, reminders, send_note, list_sessions, context_read, objectives, forget_outputs, find_tools/call_tool (the tool index), plus runtime/output-guardrails. |
| Objectives | `Objectives` (`objectives.rb`, `objectives_backing.rb`, `objectives_edit.rb`), `ObjectivesCommand`, `ObjectivesRecord`, `ObjectivesCheck`, `ObjectivesTrack`, `ObjectivesAudit`, `TurnStages::Objectives` | The session's list (a note), the model's moves and their backing, `/objectives`, and the side readers of the record: Check this, the tracker, System 1's audit. See [internals/objectives.md](internals/objectives.md). |
| Bundles | `lib/samagotchi/memory_bundle/*`, `BundleCommand` | `chi bundle`: install/upgrade (3-way, with a text merge of edited memories), build, uninstall; the install record under `.bundles/<name>/` that the guardrail and plugin loaders read ([internals/bundles.md](internals/bundles.md)). |
| Background | `Samagotchi::Worker`, `Samagotchi::SessionManager` | `SessionManager` (`session_manager.rb`, its parts in `session_manager/`: spawn · worker_command · listing · delivery · lifecycle · removal · emptiness) forks/spawns one worker process per session. The worker process's main (owner lock, detach, signals, project env, what it does as it leaves) is `WorkerBoot` (`worker_boot.rb`), which the boot string loads directly. Its `Worker` builds the `Engine` and `Bridge` (no terminal rendering) and runs queued turns. The spawned process (own process group) forks the worker, which `setsid`s and is reparented to init once its starter exits (it waits until the worker holds `owner.lock`, so the spawner's `Process.detach` waiter tells a starting worker): nothing that walks the spawner's process tree reaches it (`SAMAGOTCHI_WORKER_DETACH=1`, `detach_from_spawner`). The lock's pid is the worker's; `spawn`'s `child_pid` is its starter's. |
| Web | `Samagotchi::Web::App`, `Samagotchi::Web::Server`, `Samagotchi::Web::SessionHub` | Rack+WEBrick on one port, `127.0.0.1:4567` (index.html + `/api/*` + SSE); with `web.host: lan` also on this machine's LAN address, behind an access token (`Web::Lan`, `Web::Token`). The hub is chi web's projection of the session list, pushed to every tab over `GET /api/events`. |
| Sessions | `Samagotchi::Session`, `SessionManager` | File `sessions/<uuid>.json` + sidecar `input/`/`output/`; retention 14d/500, `updated_at desc`, lazy sweep. |

## Entry points

- `LaunchMode.resolve` picks the terminal's mode: `:attached` (plain `bin/chi`, `-p`,
  `--resume ID`, `--attach ID`, `-v`) or `:one_shot` (`--non-interactive`). `--memory`
  and `--mute` are session fields (`preloaded_memory_names`, `muted_memory_names`) the
  worker reads when it builds its `Engine`; `MutedMemories` filters the prompt's index and
  the tool host's `memory_read`.
- One-shot → builds `TerminalUI`: the `-p` prompt's one turn (a new session, `--resume ID`'s or
  `chi scratch`'s) under an `OwnerLock` of kind `"tui"`; bare `--non-interactive` is a no-op.
- Attached (`bin/chi`, `-p`, `--attach ID`, `--resume ID`) → `TerminalUI::AttachLauncher`: no `Engine`
  and no `OwnerLock`; finds or starts the session's worker and runs `TerminalUI::AttachedLoop`
  as a client of its Bridge (`BridgeClient#follow`, `post_turn`, `post_command`, `cancel`, `answer`,
  `dismiss_question`; opening the SSE connection answers `BridgeClient::StreamOpen::Opened`, `Refused` or `Unreachable`). The worker runs in the session's `working_directory`, so `!cmd` and
  the tools don't depend on where the terminal attached from.
- `bin/chi web` → builds `Web::Server` (Rack+WEBrick on `127.0.0.1:4567`, `--port`/`SAMAGOTCHI_WEB_PORT`, `--open`;
  `web.host: lan` adds a LAN address, `--new-token` replaces its access token).
- `bin/chi sessions {list,stop,restart,archive,unarchive,delete,prune,clean,stats}` (`SessionsCommand`; not the session's `SessionCommands`) → retention & ordering (`SessionRetention`, `updated_at desc`, dry-run, test-only); `stop` is `SessionManager.stop_session(wait:)`, which waits for the worker to release `owner.lock`; `delete` (`SessionDeleteCommand`) is `SessionManager.delete_session(stop:)`, which the TUI's `/exit --delete` and the web's `DELETE /api/sessions/:id` use too.
- Session commands (`chi send`, `answer`, `note`, a session's `context`, `sessions list/stop/restart/archive/unarchive/delete`) →
  `SessionAccess` (`session_access.rb`): what they ask of a session goes through one backend object,
  `SessionAccess::Local` (`session_access/local.rb`) on this machine's files and workers; a `--wait`'s pre-send state
  (cursor, baseline, own turn) is `prepare_wait`'s `WaitStart`. `SessionAccess::Contract` lists which commands and flags
  run against a remote and which on this machine only.
- A one-shot's `TerminalUI` builds the `Engine` in process; otherwise the session's `Worker` (`lib/samagotchi/worker.rb`, spawned by `SessionManager`) builds it.

## How chi launches itself

chi starts chi in several places, and each must land on the same install whoever starts it (a terminal on another
Ruby, chi web, the macOS helper under launchd). The **chi home** (`ChiHome`, `chi_home.rb`; recorded in
`$XDG_CONFIG_HOME/samagotchi/home.json` by `chi home set`, or once by `chi bootstrap` / `chi update`:
[configuration.md](configuration.md#the-chi-home)) names that install: a Ruby and its gem path.

**One mechanism.** `ChiHome::Record#boot_argv(run:)` is `[home ruby, "-e", "Gem.paths = {'GEM_HOME' => …,
'GEM_PATH' => …}; <run>"]`: the gem path goes into the boot string, never into an environment, so the tools a worker
runs keep the spawner's GEM_HOME/GEM_PATH (or none), and a stray one in the spawner's env can't move chi off the
home. `ChiHome::CHI_BOOT` (`gem 'samagotchi', '>= 0.a'; load Gem.bin_path('samagotchi', 'chi')`) plus `"--"` and
the arguments runs the home's newest `chi`. Each site asks `ChiHome.current` at launch time; it is nil (and the site
keeps its own argv, as before the home) without home.json, for one that isn't its shape (warned once), when the
home's Ruby is gone, when no `samagotchi-*.gemspec` is under its gem path, and from a source checkout.

| Site | With a home | Without |
|---|---|---|
| `SessionManager.worker_command`: every worker (attach, `chi send`, chi web, delegate and Verify-fresh children, `resume_session`, `:restart`) | the home's ruby, `Gem.paths`, `>= 0.a` with the fallback pin (`ChiHome.fallback_version`: the spawner's version when the home has it, else the home's newest; a home older than the spawner is warned once); a chi that still can't load writes one `boot_failed` line to `SAMAGOTCHI_LOG_FILE` and exits 1 | `RbConfig.ruby -e` with `>= 0.a` (a checkout: `-I lib`) |
| `Web::Server.reexec_command` (chi web's restart) | `CHI_BOOT -- web …`; the `:no_wrapper` refusal never applies; a home whose newest chi is older than this one is passed over (logged `restart_home_older`) | `[RbConfig.ruby, wrapper, …]` (`$PROGRAM_NAME` in a checkout) |
| `Web::UpdateOps#update_argv` (the **Update** button's child) | `CHI_BOOT -- update --to V --no-desktop --json` | `[RbConfig.ruby, wrapper, update, …]` |
| `UpdateCommand` | on another Ruby than the home (`Record#running_here?`): exec `CHI_BOOT -- update …` once (`SAMAGOTCHI_UPDATE_IN_HOME=1`: an older home chi ignores it; `SAMAGOTCHI_UPDATE_TYPED="VERSION COMMAND"`: who was typed and what updates it, for the row `chi you typed`, passed on at the hand-over); the install (`GemUpdate`) runs `ChiHome.gem_bin` with `ChiHome.install_env` (the home's GEM_HOME/GEM_PATH for that child, `mise`'s dir on PATH); the hand-over execs `CHI_BOOT -- update --no-gem --gem-from …` | this Ruby's `gem`, the wrapper |
| `BootstrapCommand` (commonmarker) | `ChiHome.gem_bin` + `install_env`; installed? = in the home's specifications | this Ruby's `gem` |
| `ThisChi.current` (the desktop bundle's launch file, `chi update`'s child for it) | argv `CHI_BOOT + ["--"]`; `runs?` / `launch_problem` (`HelperLaunch`) check only absolute argv entries | `[ruby, wrapper or bin/chi]` |
| `InstalledVersions`, `Web::UpdateCheck` | the home's specification dirs and gem dir | the running process's |

Unchanged: `ContextProviders`' `{ruby}` (`RbConfig.ruby`: the home's ruby inside a home worker; it runs under the
project env below, so a `mise env` that sets GEM_HOME reaches it), `chi bundle
try/test/check` (`-I LIB_DIR`), hooks (in-process). The worker's boot string, `run_session_loop(id, state_dir:)` and
`SAMAGOTCHI_BOOT_FALLBACK` stay the cross-version contract (`spec/worker_contract_spec.rb`): the home only adds the
prelude in front. The string names `WorkerBoot.run_session_loop`, the worker's main. An older chi that wakes a
session doesn't read home.json and starts its worker as before.

**The tools a worker runs** follow the project, not the boot, and only they do: a spawned worker
(`WORKER_PROCESS_ENV`; never an in-process loop) calls `ProjectEnv.compute` in `WorkerBoot.run_session_loop`, after the owner
lock and before `Worker.new`, and installs the result (`ProjectEnv.install!`; a frozen `ProjectEnv::Overlay`,
`{key => value or nil}`). Its ENV is never written: chi's own process (LLM calls, `HostKeys`, Net::HTTP proxies,
Config, Paths, hooks, plugins) keeps the spawner's env. The overlay is the session folder's `mise env -C DIR --json`
(mise's `__MISE_*`/`MISE_SHELL` unset; the spawner's GEM_HOME/GEM_PATH unset when the first `ruby` on PATH changes,
unless mise sets them; never `HOME`, `XDG_*`, `SAMAGOTCHI_*`, `CHI_REMOTE`, `RACK_ENV`, `CI`), `ChiShim`'s dir
(`$XDG_STATE_HOME/samagotchi/bin`, only a `chi` that execs `Record#boot_argv(run: CHI_BOOT)`) first on PATH when there
is a home, `SAMAGOTCHI_PROJECT_ENV` (`mise:<ruby>` or `none:<reason>`, for `chi self`) and
`SAMAGOTCHI_PROJECT_ENV_ORIG` (the worker's own value of each key it changes). It is merged into: `execute` and
`task_create` for the owner's turns (`Builtins.project_env`, less `SpawnEnv::SANITIZED_ENV_KEYS`; never a
participant's turn), `!cmd` (`SessionCommands#shell`), context sources (`ContextFetch`) and MCP servers (the mcp
bundle's `server_env`). A worker started from the worker inherits its clean ENV. A `chi` a tool runs (through the shim or not, a fresh
process with the tools' env) takes the worker's values back from the record in `bin/chi`, before anything reads
config (`ProjectEnv.take_orig!`): its own API keys and proxies, and the env of any worker it starts, are the
worker's (`ChildEnv` still drops the record and marker for a child). `restore_env` never returns a reserved key and
returns `DYLD_*`/`LD_*`/`RUBYOPT`/`RUBYLIB`/`RUBYGEMS_*`/`BUNDLE*` only as unsets. Hooks run in-process, with the
worker's env. Specs never reach a real mise: `SAMAGOTCHI_MISE_CLI` (only that path when set) points at a missing
file. User side: [sessions.md](sessions.md#project-env).

**Checking it.** `chi home doctor` (`HomeDoctor`) reads home.json and what should follow it, each condition's text
from its owner: `ChiHome.problem`, `HomeNotice.mismatch` (also the once-a-day notice `bin/chi` prints at a TTY on
another Ruby), `HelperLaunch#launch_problem` / `#home_problem`, `ChiShim.problem`, `ProjectEnv::NO_MISE` and
`ProjectEnv.last_warning` (the newest `project_env` / `project_env_applied` record for the folder, from the debug
log's last 4 MB). Rows: [configuration.md](configuration.md#checking-it-chi-home-doctor).

### What each process loads

Each entry point requires what it uses, so a process loads its own part of chi and no more:

| Process | Entry | Loads |
|---|---|---|
| a worker | the boot string's `samagotchi/worker_boot` | the boot, then the Worker, its Engine and Bridge; no TerminalUI, no Reline |
| `chi <subcommand>`, `chi self`, `chi web push` | `bin/chi`, then the subcommand's file | that command's closure; no `engine.rb`, no Reline (`chi --version` 27 of chi's files, `chi sessions list` about 270) |
| the attached TUI | `bin/chi` → `terminal_ui/attach_launcher` | the TUI, Reline and its Bridge client; no `engine.rb`, no tool that runs (`tools/execute`, `tools/builtins`, `tools/task_runtime`) |
| chi web | `bin/chi` → `web/server` | the control plane; no `engine.rb`, no tool that runs (as the TUI) |
| the one-shot (`-p X --non-interactive`) | `bin/chi` → `terminal_ui` | TerminalUI and an Engine of its own |
| outside callers (a script, `chi bundle try`'s sandbox, the suite's `fork_chi` preload) | `samagotchi` (`lib/samagotchi.rb`) | eager: everything a turn needs |

`bin/chi` never requires the umbrella `samagotchi.rb`: each branch requires its own file (`samagotchi/session` before
the `--resume`/`--attach` id check, `samagotchi/terminal_ui` before the one-shot). The rule: **a file requires what it
names**; `autoload` only for a constant defined in one file, never for a namespace other files reopen (that fires
the autoload from inside the reopening file and ends in a `NameError`). `spec/require_cycle_spec.rb` pins it: no
`engine.rb` or Reline for `chi --version`, `home`, `sessions list` and `schedule list`, no TerminalUI or Reline in a
worker, and (its thin client load budgets) no turn loop, bundle updater, `tools/execute`, `tools/builtins` or
`tools/task_runtime` for the attached TUI and chi web.

The clients name tools and the session commands without loading them. A tool's name and the fixed texts it writes
into results (`Execute::HANDED_OVER`…) live in `ToolNames` (`tool_names.rb`, no requires), which the tool classes
read their constants from and the display code (`ToolActivity`, `ToolView`, `FileRef`, `Objectives::Backing`) reads
directly. The session commands' names, the built-ins' registry and its class-level reads (`builtin_name`,
`builtin_registry`, `ui_only_entry`, `ui_only_refusal`, `delete_on_exit?`, `SHELL_BANG_PREFIX`…) live in
`SessionCommandCatalog` (`session_command_catalog.rb`), which the TUI, chi web, `chi send` and `PromptHistory`
require, and so does every caller of its class methods; `SessionCommands` (the runner, worker-side: `!cmd` runs
`Tools::Execute`) only includes it, for its constants. A new client-side read of either goes to the table or the
catalogue, never to the class.

## Codes beside words

Anything chi stores (a file, a history row, a session field) or sends across a process (a Bridge or chi web
answer, an event, a remote's reply) carries a machine **code** beside its **words**. The words are for display;
no reader matches them to decide anything, except as the fallback for data an older chi wrote without the code
(keep that fallback: compat N-1). Rewording a sentence then never reclassifies a stored row or a remote's answer.
The house examples: an exception's `reason` symbol (`SessionContinue::Refused#reason`, `ArchiveRefused#reason`); a
wire refusal's `{error: <code>, detail: <words>}` (`DeliverResult::STOPPED`); a turn's stop facts (`LastTurn`'s
`error_kind`, `cancel_reason`, `stopped_by`); a schedule history row's `code` beside its `detail`
([Scheduling](scheduling.md)). Code→words tables sit at the edge that shows them (`ASK_BUSY_WORDS`,
`question_card.js`). Model-facing text is never reworded for this (the prompt cache): a key goes beside it. Where a
reader can only see words (tool-output prefixes in old messages, which `ToolActivity` and chi web's read view
match), a sync spec pins the words to the Ruby that writes them (`spec/tool_output_prefix_sync_spec.rb`; also
`spec/pages_name_sync_spec.rb`).

## Facts and operations

The session modules come in two kinds. **Facts** read files and answer: the session files and the listing, the
inbox's file queue (`SessionInbox`), the owner lock (`OwnerLock.for_session`), the chain walkers
(`SessionChain::Links`, `Successor`, `Sharing`), the schedules file and its questions (`anchor_heads`, the
protection holds). **Operations** change the fleet: spawn, deliver (`InboxDelivery`), stop, archive, delete,
continue, a schedule's tick and firing. The rule: **a fact never calls an operation; an operation may call facts.**
So the many readers of a fact (the Worker, the Bridge, ReplyWait, chi web) don't load or depend on everything the
operations reach, and a new reader can't start a worker by accident.

It is not true yet. Today's known exceptions, all inside one class cycle:
- The listing (`SessionManager.session_rows` / `snapshot` / `fleet` / `children_of` / `descendant_ids`) lives on the
  manager and runs `SessionContinue.repair_interrupted` first, so every listing reader (`ChildrenStatus`,
  `DelegateRule`, `ChildMove`) reaches continue through it. An operation (a continue, an archive, a link's or a
  chain's delete, the delete sheet) makes one `SessionManager::Snapshot` per stretch with no lock taken, no wait and
  no write between (`SessionManager.snapshot`: the repair, then one summaries listing) and asks every question of it:
  its `#fleet` (`SessionManager::Fleet`: one session's subtree, a `SessionRow` built only for the children it asks
  for) and its `#links` (`SessionChain::Links` over the same listing). The facts (`Links`, `Successor`,
  `SessionChain`, `SessionProtection`, `Schedules`) take it as `snapshot:` and never make one: without it they list
  for themselves, without the repair. The subtree helpers (`children_of`, `descendant_ids`, `DelegateRule#plan`,
  `ChildMove.plan`, `SessionContinue.open_children`) make one when given none, as `.fleet` did. A chain delete's
  delegates' protection check, after its owner-lock settle wait, takes none. The freshness rule is in Snapshot's
  class comment. Only the full lists (`session_rows`) build every session's row.
- `Schedules` is one class for the file's facts and the tick: the chain walker (`Links#anchor_heads`) and the
  protection check (`SessionProtection`) build a whole `Schedules` behind a deferred `require`.
- Chain delete and the manager's removal call each other (`delete_session` takes `SessionChain::Delete`, which
  calls back into the removal), and `SessionRetention` deletes through the manager.

`spec/architecture/class_cycle_spec.rb` pins it: the largest strongly connected component of the class reference
graph (Prism scan, an edge from each reference's lexical scope to the constant it names) stays at or below its pin
(the spec's `pin`: the size measured, with the date). A failure lists the component: a new two-way reference joined
it. Remove the reference (pass the fact in, move it below the operation) rather than raise the pin; when a change
shrinks the cycle, lower it.

## Session retention & ordering

- **Files:** `~/.local/state/samagotchi/sessions/<uuid>.json` + `<uuid>/input|output|owner.lock|bridge.json` (XDG-aware), and the `<uuid>/stopped`, `<uuid>/starting` and `<uuid>/archived` marker files. Durable schedules belong to the machine, not a session: `~/.local/state/samagotchi/schedules.json` and its `schedules.lock`, next to `sessions/` ([Scheduling](scheduling.md)).
- **Single owner:** the process running a session's Engine (its worker, or a `--non-interactive` one-shot) holds a flock on `owner.lock` (`OwnerLock`); a second owner backs off, and the web answers 409 for a session a one-shot owns. That owner is also the one writer of the session's `turn_drawings.jsonl` (a worker's Bridge, a one-shot's own accumulator); a fork's copy of its parent's lines is written before the child's worker spawns.
- **Status:** `status` is turn state (`idle`/`running`); liveness is the lock. A stop is the `<uuid>/stopped` marker (`Session.mark_stopped`; a resume removes it), which `Session.load` and `.summary_from_file` read as status `stopped`, so no other process rewrites a worker's session file. A resume writes nothing else: the worker, holding the lock, turns a status from before it idle (`Worker#settle_stale_status`: `stopped` with no marker, `error`, a `running` no turn is behind; not a new session's `running` whose first prompt waits), and saves at start whatever the status, which stamps `updated_at` as the resume's save did (a session woken with no turn stays young for the sweep). N-1: a newer spawner starting an older worker (a checkout's chi spawning the installed one) loses that reset; a restart covers it.
- **Starting:** every spawn marks the session starting (`<uuid>/starting`, `{pid, at}`, `StartingMarker`) until its worker holds the lock: `spawn_worker_for_session` writes it with its own pid before `Process.spawn` and the starter's after (the starter lives until the worker holds the lock, at most `WORKER_START_GRACE`; a spawn that raises or whose starter is gone leaves none), `spawn_session` before the new file is saved, and `Worker#start` removes it. It holds for 60 s at most, and only while the pid it names runs. A resume claims it (`StartingMarker.claim`, a link(2): of resumes racing from any processes one wins), then reads the owner again. A stop marker cancels the hold-off (`start_pending?` = starting and not stop-marked) for a start marked before the stop only: of two sends after a stop, the claim lets one spawn. The stop marker carries its own `at` (`{"at"}`, on the starting marker's clock; `Session.stopped_at`), an older chi's empty one its mtime. The sweep, archive (`:starting`) and delete (refused as an owned session) honour it. N-1: an older spawner writes none for a resume (the owner checks stay); an older worker never leaves one it was given (every worker clears it at start); a leftover one is stale by age or pid (a claim's temp files a kill left, `starting.*`, count as skeleton); a 0.160 spawner or chi web still holds off on a fresh marker under a stop (it reads `starting?` before the stop), until the start ends or 60 s. `SessionManager` keeps only its starters' pids, for chi web's restart to adopt (`live_spawn_pids`), and decides nothing from them.
- **Deleting:** `delete_session`, the retention sweep and a failed continue's cleanup use `remove_files` for the session JSON, sidecar dir, plugin state, attached context, participant grants, System 1 runs and context-candidate records. `SessionStores` registers the sidecar filenames and the removal categories (what a delete removes), `SessionProtection` its protectors (what refuses one: an enabled schedule's anchor, head and target; fail-closed); `remove_session_files` deletes the whole sidecar directory, so those files need no individual removal path. The JSON and dir go through `remove_session_files`, holding the owner lock (kind `deleting`, which `stop_session` never signals; not waited for: a worker that took it since the check keeps the session) and reading the starting marker again under it (a resume that claimed the start just before keeps the session; one after it sees the lock held). N-1: an older chi's stop reading the owner then would TERM the deleter (chi web, the CLI) in that moment; an older reader shows the kind as unknown. `Session#save` of a session read from its file (or saved once) skips a file that is gone (log `save_skipped_deleted`) rather than recreate it; only a new session's first save creates one.
- **Worker presence:** whether a worker is up, coming or held off is read once per decision as a `WorkerPresence` (`worker_presence.rb`, a `Data.define`), the deciders' one reader of those facts (display and list rows still read `session_owner` / `WorkerLink` themselves): the owner lock's holder, the stop marker (`stop_marked?`: the only "stopped" a decider reads, never the session file's status), the `starting` marker (`StartingMarker`, `starting?`, `start_pending?`: every spawn writes it, see Starting), the archive marker, the session file's existence, and the `WorkerLink` outcome when asked (never the file itself: a scratch session's flag is read by `WakePolicy`, last). The deciders read it: `resume_session` (tui, owned, `resume_held_off?`), the session inbox's `WakePolicy` (a ring, a push's wake, a note, a fresh verdict, `wake_for_report`, `deliver_turn`'s two liveness checks, `WorkerBoot`'s leave: below), `Local#wake`/`#worker`, `AttachLauncher`, `Schedules#busy_reason` (its state's answer through `SessionLifecycle`: `Reading.derive` and `ALLOWED`), archive, delete and the retention sweep. Each keeps its own subset of the facts and their order.
- **Session inbox:** a delivery into a session (`InboxDelivery.deliver(kind, id) { |at| write }`, `session_inbox_delivery.rb`) runs one path: resolve the link (`InboxDelivery::Head.resolve`: push and a fresh verdict are pinned to the id named; a send and a note go to the chain's newest link, and for a send (a kind that starts an archived link) a continue of the reached link in flight (`ContinueIntent.in_flight`: `continue.json` written, `continue.lock` held, the successor not saved yet) gives `:continuing` with the successor's id, which chi send asks again for a moment and then refuses; a note needs no such check (`NoteMove` moves or adopts it); a ring's file stays with the parent `parent.json` names and its wake goes one hop, to the link whose `ChildReports` reads that file; only an archived id is walked, with one `Session.list`: `SessionChain::Links#first_live`), refuse before any write (a gone session; a one-turn run's or a scratch session for send and a note), write with the kind's own writer (formats unchanged), read `WorkerPresence` once, and apply the kind's `WakePolicy` row. `decide` reads in one order for every kind: gone, one-turn run (`:owned`), owned (`:live`), the stop marker (`:stopped`: the only "stopped", the file's status never decides; send un-stops), archived (send alone starts one), starting (`:starting`, never a second spawn), the kind never starts (`:none`: a note, a fresh verdict) or wasn't asked to (`:off`), scratch (the session file is read only here), else `:start` through `SessionManager.start_for_inbox` (`resume_session`, its claim on the starting marker; it answers `:woken` only when it spawned the worker, `:starting` when another start won the claim, `:live` when a worker took the lock since). N-1 gap: a session file that says `stopped` with no stop marker (stopped before the marker existed, or a resume whose spawn failed after it cleared the marker) is woken, and an older worker, which has no `Worker#settle_stale_status`, exits on its first pass; the wake still reads `:woken`, and each later ring or push spawns another such worker (bounded by the rings and pushes). Restarting chi on the new version (`chi web`, the workers) closes it. `InboxDelivery.wake` is the wake half alone (`wake_for_report`, a failed continue's rings). On it: `ChildRing.ring` (its start on a thread), `Local#context_push`'s wake (its outcome is `ContextPush#wake`, the push line's ending), `NoteDelivery.deliver` (every note writer a person or another session drives: `chi note`, `send_note`, `chi broadcast`, chi web's notes route; `NoteDelivery::Result#id` is the link that has it, `#asked` the one named; `/objectives` passes `pin: true`: its list is its own session's) and `VerifyFresh.forward` (`:fresh_verdict`: the child's parent, pinned, no worker). Send keeps its Bridge/file flow in `SessionManager.deliver_turn`, which resolves nothing (it acts on the id it is given: an archived link gets the message and comes back); chi send resolves the head first (`SessionAccess#head`, remotely `GET /api/sessions/resolve?head=1`), while the web composer, a participant's turn, `delegate` follow-ups, `Plugin::Sessions` and `Schedules` stay on the id they name; its two liveness checks (before the post, after a file's write) read the sender's row (`WakePolicy.for_sender(client_id)`, `ClientId.wake_kind`: a person's — chi send, a web tab, a TUI — is `:send`; a schedule, a plugin, a delegate follow-up and a participant have rows of their own, any other id `:automatic`, which start an idle session but neither un-stop nor start an archived link: refused before the write, `DeliverResult::STOPPED` / `ARCHIVED`) and leave the other refusals to `resume_session`'s wording. One row is not a delivery: `:leave`, `WorkerBoot.run_session_loop`'s successor as a worker leaves (input left after a signal, an idle exit's or `/exit`'s input or rings, a restart), read on a fresh presence once the lock is free: a stop that landed as it left starts none for any way out (`resume_session` would clear the stop; logged `respawn_dropped`, `restart_dropped` for a restart, whose reminders go with it), the input and rings stay for the next start. The notes a spawn writes into the session it starts stay direct `SessionInbox.write_note` calls, pinned by construction: spawn_session's chain note, `ContextMove`'s notes, `Objectives.carry`, `ChildMove`'s note to a moved child. So does a worker's own note into its session from plugins (`Engine#plugin_note`: a `/reload` switch, a switched-to version's first hook failure), worker-side. A continue moves the previous link's waiting notes to the new link last in its `before_spawn` (`NoteMove.move`), a failed one gives them back before the link goes (`NoteMove.give_back`), and the new link's worker adopts what the archived links before it get after their continue (`NoteMove.adoption`, from `WorkerInbound#absorb_notes` and `Worker#start`: back along the chain through up to 8 archived links, from each only notes from the creation of the link that continued it, never an objectives list). `write_note` refuses a session with no file and no folder (`Session::NotFound`), so a late writer can't bring back a deleted link's folder.
- **Retention:** 14 days / 500 cap (env `SAMAGOTCHI_SESSION_RETENTION_DAYS`/`MAX_COUNT`, optional `KEEP_STATUS`), live-owner and starting guard (looked at again right before a session's files go), only when `*.json` present; lazy sweep at most once per `session.sweep_interval_hours` (default 24) from the session hub's full-probe tick (and on `GET /api/sessions`, which the page no longer calls), manual via `bin/chi sessions prune --dry-run`.
- **Ordering:** `Session.list(sort:,order:,limit:,offset:)` and `GET /api/sessions?sort=&order=&limit=&offset=` default `updated_at desc`; Web UI sort/filter/pagination.
- **Test hygiene:** `test_run` flag when `SAMAGOTCHI_ENV=test`/`RACK_ENV=test`/`CI`, targetable via `prune --test-only` / `clean`.

## Core and UI

Samagotchi is split into a **core engine** and a **terminal UI**. The core holds all
agent logic and can be used without any terminal rendering; the UI is a thin layer on top.

| Layer | Class | Responsibility |
|-------|-------|----------------|
| Core | `Samagotchi::Engine` | System prompt, memory injection, tool declarations, session lifecycle, the model↔tool loop (`run_turn`). No terminal coupling. |
| UI | `Samagotchi::TerminalUI`, `TerminalUI::AttachLauncher` / `AttachedLoop` | The attached TUI: rendering (ANSI, spinner, status line) and the terminal's own commands over the worker's Bridge. `TerminalUI`: the `--non-interactive` one-shot host, which delegates all core work to its `Engine`. |
| Model loops and adapters | `KernelLoop`, `LLM::ChatLoop`, `Samagotchi::Client`, `LLM::OpenAIChat`, `LLM::AnthropicMessages`, `LLM::HTTP` | The model↔tool loops and the HTTP adapters they talk through (see "Model loops and adapters"). |
| Bridge (SSE/HTTP) ([internals/bridge.md](internals/bridge.md)) | `Samagotchi::Bridge`, `SessionManager`, `bridge/{http_io,request_gate,accept_loop,question_routes,recap_route}.rb` (`HttpIO`, `RequestGate`, `AcceptLoop`, `QuestionRoutes`, `RecapRoute`) | The **single live client transport**: an SSE read stream + HTTP POST turn/cancel/answer surface that attaches to a worker's existing `Engine` through its event log, turn state, question desk and steer cut (`Engine#event_log`, `#turn_state`, `#question_desk`, `#steer_cut`, which the Worker hands it). Every session worker starts it (bound `127.0.0.1`, localhost-only), and it answers only a request that names its secret (`X-Chi-Bridge`, from the worker's 0600 `bridge.json`). |
| Web (Rack) | `Samagotchi::Web::App`, `SessionManager` | Single-port `127.0.0.1:4567` control plane via `rack`+`webrick` (serve `index.html` + `/api/*`). With `web.host: lan` (or one of this machine's IPv4 addresses) the server also listens on that address, where every request needs the access token, this machine's on loopback too (`App#token_gate`: the `chi_token` cookie, on loopback a value derived from the token (`Token.loopback_cookie`), or `Authorization: Bearer`; chi web prints a `Local:` link with a one-time code; [CLI](cli.md#chi-web-on-your-phone)). Experimental: behind an auth proxy (`web.public_url`, `Web::ProxyGate`) every request needs the token, this machine's too, and one that came through the proxy also the configured identity header for the owner ([configuration.md](configuration.md#behind-an-auth-proxy)). A request goes through, in order: the Host check (`local_host_header?`: loopback names, the LAN address, the public host), the cross-site check (`cross_site?`: Origin this server's or the public origin, no `Sec-Fetch-Site` cross-site/same-site on a POST or `/api`), the frame check (`framed?`: a frame/embed/object load from another origin, 403 `framed`; every HTML answer carries `X-Frame-Options: DENY` and `frame-ancestors 'none'; frame-src 'none'`, so a page's own frames can't navigate either), the token gate (`token_gate` → `principal_for`, `proxied_principal` for a proxied request; the `?token=` / `POST /api/token` trade sets the cookie, `__Host-chi_token` through the proxy; with `web.public_url` a direct request takes Bearer only, and with it or LAN mode chi's token-less `/api/info` probe gets `probe_info`), then the route's permission (`Principal#permits?`). It talks to each worker's Bridge (`App#relay`, `bridge_get`; `/stream` proxies it, and a closed tab ends the proxied stream within `STREAM_POLL`) and reads the session files; no `Engine` of its own. Markdown (`web.markdown`) is rendered here only (`Web::MarkdownRenderer`): the answers it serves, card bodies, and `POST /api/render` for a text the page already shows. `App` keeps the gate, `ROUTES` and the helpers the handlers share; its handlers live in mixins it includes, each a `Web::` module with private methods: `SessionAccessRoutes` (`web/session_access_routes.rb`), `ParticipantAccess` (`web/participant_access.rb`), `ParticipantsAdmin` (`web/participants_admin.rb`), `ParticipantReview` (`web/participant_review.rb`), `MessageDisplay` (`web/message_display.rb`), `SessionShow` (`web/session_show.rb`), `SessionCreate` (`web/session_create.rb`), `AskCreate` (`web/ask_create.rb`: a create that answers its first turn), `SessionControl` (`web/session_control.rb`), `PushRoutes` (`web/push_routes.rb`) and `ProxyGate` (`web/proxy_gate.rb`). Exact paths in `GATE_FREE_PATHS` are served before the token gate (the fragment trade's script, and the Home Screen app's manifest, service worker and icons). `bin/chi web` entrypoint. |
| Sessions | `Samagotchi::Session`, `SessionManager` | File-based `~/.local/state/samagotchi/sessions/<uuid>.json` + sidecar `input/`/`output/`; retention (14d/500) + ordering (`updated_at desc`). |

- `bin/chi` in one-shot mode (`--non-interactive`, see `LaunchMode` above) builds `TerminalUI`.
  `TerminalUI#run` builds the session (new, `--resume`'s or `chi scratch`'s), runs the `-p`
  turn with the answer alone on stdout and the session lines on stderr, and exits.
- A session's `Worker` (spawned by `SessionManager`) builds its `Engine` (no terminal rendering).
- `bin/chi` in attached mode (every interactive run) builds no `Engine`: `TerminalUI::AttachLauncher` finds
  or starts the worker, and `TerminalUI::AttachedLoop` is a client of its Bridge
  (`BridgeClient#follow` for events, `post_turn`/`cancel`/`answer` for input). It
  renders through `EventRenderer`, on an `AttachedView` that
  draws on a `Screen`: a live region at the bottom of the terminal (activity row,
  prompt, status/notes/hints) under normal scrollback. From a turn's 3rd tool call the
  activity slot gets a second, dim row: the turn's tool tally (`TurnTally`, seeded from the
  snapshot's tool parts on a mid-turn join). Reline still reads the input,
  but `RelineSeam` (prepended to `Reline::LineEditor`) sends its drawing to the
  `Screen`. The saved history and cards in a join or resync are rendered by
  `TerminalUI::JoinReplay` with the loop's screen, view, link, gap clock and renderer.
  The loop's concerns live in mixins under `terminal_ui/attached_loop/`: `AttachedLoop::Composer`, `Questions`,
  `Queueing`, `Sending` and `ExitCommands` (the `/exit` ask's reply text is `TerminalUI::ExitLines`).
  With input from a pipe (`chi -p X </dev/null`), `TerminalUI::OwnTurns` keeps this
  run's own prompts until their turns end; `#run` distinguishes a stopped turn, an empty answer and a
  prompt this terminal removed before it ran (all exit 1), as well as chi's other outcomes.
  Without a capable terminal it falls back to `PlainSurface` (append-only).
- The browser's page (`lib/samagotchi/web/public/`: `app.js`, the owner's and a participant's alike, with
  `participant_main.js` for what is a participant's) is a client of chi web: where its state lives, which redraw follows which write, its render idioms, stale-answer guards,
  storage keys and streams are in [internals/web-frontend.md](internals/web-frontend.md).

#### Using the core

```ruby
engine = Samagotchi::Engine.new(model_name: "gemma4", memories: [])
session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd)

engine.run_turn(session, "hello", on_event: nil)   # => LLM::ModelResult (`.output`)
```

#### The `on_event` seam

`run_turn` accepts an optional `on_event:` callable that receives an event stream. It
forwards the raw `KernelLoop` events unchanged (the low-level contract) and adds a few
higher-level events so UIs get clean turn boundaries without inferring them:

- `:turn_started` — `{ session_id:, prompt:, turn_id:, cut_after: }` (`cut_after`: the seconds a cut waits for this
  model's thinking, `0` = never; plus `continue: true` for a continue turn, `resumed: true` for a step-limit Continue,
  `images:` with the prompt's image refs)
- `:turn_completed` — `{ turn_id:, result:, turn_summary:, display_pending: }` (`result`: the final
  `LLM::ModelResult`; Engine event (clients get it without `result`); `display_pending`: `after_turn` hooks may still
  present the answer)
- `:turn_canceled` — `{ turn_id:, cancellation_reason:, cancelled_by:, duration_ms: }` (`cancelled_by`: the bundle or hook label that
  stopped it, for `cancellation_reason: :hook`; else nil)

These are the Engine's raw events. The worker's SSE projection omits `call` from
`:tool_call_started` and `result` from `:turn_completed`; the answer remains in
`turn_summary.output`.

A turn started with `origin:` (a `TurnOrigin`, or its Hash) carries it on each of these (and `:turn_failed`), as
the Hash `{client_id:, enqueued_id:, author:}` with only the fields set (`TurnOrigin#to_h`).

Every event is a `Hash` with a `:type` symbol key; the sink must not raise (the Engine
rescues sink errors). A new UI (web, API) supplies its own `on_event` and
renders whatever it needs from the stream + final `Result`. The public Engine API:

```ruby
engine.run_turn(session, prompt, on_event: nil, max_iterations: nil, cancel_controller: nil, # nil: turn.max_iterations
                max_tool_output_chars: nil, pending_input: nil, continue: false, origin: nil,
                images: [], id: nil, resumed: false, resume_from: nil)   # resumed/resume_from: a step-limit Continue
engine.system_prompt     # fully built system prompt string
engine.session           # current session (Engine owns create/resume)
```

The system prompt (`SystemPrompt#build`, assembled in `#system_prompt_with_index`) is the
base prompt, then the toolkit's "Not loaded in this session" line (only when the toolkit
leaves tools out), rg guidance, the identity, the model notes, the preloaded memories,
AGENTS.md (root → cwd), the appended files (`--append-system-prompt`), the toolkit's
kit prompt (a kit's `prompt:` text, only when it has one), the plugins' prompt
sections (`chi.prompt_section`, only when a plugin gives text), the memory
indexes, and last **the model** (`Model: this session runs on <ref> (host …; model key …)` and a line telling
the model to answer "which model are you" from it, not from training), the working
directory and the session id and log (Gemma's native tool declarations still follow).
The order is for the servers' prompt caches, which reuse only an exact token prefix:
what every session shares first, what changes least before what changes more, the
per-session lines last, so a new session reuses everything above them. It is built
once per loop and thinking level and rebuilt only by a model switch, changed tools or a
toolkit change (`Engine#apply_toolkit!`, at a turn's start), so the model line costs no
KV churn.
The full request layout, what breaks the cache and the rules for changes:
[internals/prompt-caching.md](internals/prompt-caching.md).

#### Subscribing to the live stream (and the bridge)

For an **always-on** worker-side consumer (an external SSE client, a second UI), take the
Worker's `Engine#event_log` and subscribe directly to that `SessionObserver`. It is a thread-safe,
error-isolated fan-out with a monotonic `event_seq` on every event:

```ruby
log = engine.event_log
handle = log.subscribe(observer: ->(event) { ... })   # observer receives {..., event_seq:}
log.unsubscribe(handle: handle)
engine.session_state_snapshot   # => { status:, message_count:, last_prompt:, event_seq: }
```

`Engine#subscribe` forwards to this event log for the Engine's own parts and the one-shot host, but worker hosts hold
`Engine#event_log` directly. The Worker reads it once after it built the Engine and hands it to the Bridge and to its
own collaborators (`ContinueOffer`, `WorkerParticipantGate`, `WorkerTaskWakes`, `WorkerInbound`), which subscribe,
announce and take the event lock on it directly. The same goes for the turn state,
the question desk and the steer cut (`Engine#turn_state`, `#question_desk`, `#steer_cut`): the Worker hands them to the
Bridge (which hands the desk on to `RelayVerifier` and `RelayWatcher`) and to `WorkerInbound`, `WorkerIdleExit` and
`ContinueOffer`, which call them directly instead of the Engine's forwards. The bridge
is the **single live transport** and runs **inside the forked session worker** (the same
process that already owns the `Engine`); every worker starts it. It keeps what a client that joins late needs
(`RingBuffer` of recent events, `TurnAccumulator` for the turn in progress, `CardStore` for cards and notices), writes
each client's stream with an `SSEWriter` (`id: <event_seq>-<epoch>` cursors, a `snapshot` or `reset` frame when a
cursor cannot be replayed), and answers HTTP routes: `GET /session/:id/stream`, `state`, `snapshot`, `tail`, `stats`
and the writes `POST …/turn`, `cancel`, `answer`, `command`, `exit` and more. Only chi's own clients reach it (never a
browser; a proxy trace is refused), and every request names the Bridge's secret from the 0600 `bridge.json`. `chi web`
proxies the stream and relays the writes. The routes, wire shapes, replay rules, refusals and the worker link
(`WorkerLink`: whether a session's worker can be reached) are in [internals/bridge.md](internals/bridge.md).


**Session hub.** The cross-session layer (which sessions exist, who owns them, what changed)
never pulls from the page: `chi web` runs one `Samagotchi::Web::SessionHub` (a thread inside
the server, no daemon) that keeps an in-memory projection of the session list and pushes
changes to every open tab over `GET /api/events` (SSE: a `snapshot` frame on every connect,
then `session` for an upsert and `session_gone` for a removal, `: ping` while idle, no replay;
and `pages`, no data, when the pages' scripts folder or a page's result changed: a `File.stat` of `Pages.scripts_dir` and
of each page's `output.json` under `Pages.state_dir` a tick, which Server.start passes as `pages_dir:` and
`page_results_dir:`, never on the first look; the page reads `GET /api/pages` again on it).
The snapshot names chi's version: a tab served by another one (its `<body data-version>`) offers a
reload in a toast, since an open tab keeps its old JS across a `chi web` upgrade. It also names
`installed`, the newest chi on this machine (`InstalledVersions`: the highest `samagotchi-<v>.gemspec`
in RubyGems' specification dirs, or a checkout's `version.rb` on disk; looked at again on each full
probe, every 10 s). A `chi` frame and the `GET /api/events` snapshot carry the full state
`{version, installed, available, update_blocked, auto, restart, auto_offers}` (`auto`: `update.auto`, `off` or `install`, which the page's
"available" wording follows; `restart`: `update.restart`; `auto_offers`: the version AutoUpdate says the page should offer
the restarts for. With `auto: install`, `restart: idle` and no block the page offers no Restart toast for a newer installed
chi, however it got installed, unless `auto_offers` names it); `/api/info` and the session-command wake response carry the same fields. `SessionHub#update_available` publishes the checker result under the hub's
Monitor, but fetching never holds it.

`Web::UpdateCheck` runs its own thread beside the hub. When `update.notify: on` (the default) or
`update.auto: install` (then with `notify: off` the hub's `available` stays nil: nothing is shown or pushed, only
AutoUpdate reads `UpdateCheck#available`), its
first RubyGems check is about 30 seconds after chi web starts, then it checks at `update.check_hours`
intervals. A stable release is available only after `update.min_age_hours` and when newer than both
the running and newest installed chi. Its atomic, mode-0600
`$XDG_STATE_HOME/samagotchi/update_check.json` keeps the check cooldown and versions already
announced across restarts, and AutoUpdate's record (`auto`, `auto_failed`; `save_auto`); its `version` is its
`StateFormat` (`UpdateCheck::STATE_FORMAT`: a file without one is an older chi's, a newer chi's keeps its version and
unknown keys through a write). `update.notify: off`
with `update.auto: off` starts no checker thread and makes no network request. `update_blocked` names why the local gem cannot be updated in place (checkout, Bundler, or
an unwritable gem directory). The page tells the owner to run `chi update`; a newer `installed`
version than the server itself still means restart chi web (its workers already run the newest chi,
[Sessions](sessions.md)). `GET /api/info` also names `newest_workers`; next to `cwd` (the folder chi
web runs in) it names `start_dir`, the folder it starts in (`web.start_dir`, `--start-dir`;
`Web::StartDir`), which a second `chi web` given another one mentions.

The three update operations live in `Web::UpdateOps` (`web/update_ops.rb`), which `App`'s routes ask for
(`handle_update`, `handle_restart_workers` and `handle_restart_web` only validate, ask and map `:started` /
`:busy` / a refusal to 202 / 409 / 503) and `Web::AutoUpdate` asks for too; the one-at-a-time rule is its mutex,
and for an install also `UpdateLock` (`update_lock.rb`, an `OwnerLock` in the config home's `samagotchi/update/`), which every
`chi update` holds: while one runs in a terminal, `UpdateOps#install` answers `:busy`.
`Server.start` hands `app.update_ops` to AutoUpdate and sets its restart lambda through `App#restart_web=`.

The owner's update routes publish progress and results as `chi_update` events with an
`operation` (`install` or `workers`), `state`, and `rows`; install events also name the target
`version` and may include a progress line. The hub retains the latest event for a reconnecting
tab's snapshot. `POST /api/update` decides itself whether this install can take a gem
(`UpdateCheck.blocked_reason`: a checkout, Bundler, an unwritable gem dir → 409 `update_blocked`), so
it holds with `update.notify: off`; a child that prints no rows fails with its own last line, a child still running after
30 minutes (`UpdateOps::UPDATE_TIMEOUT`; it has a process group of its own) is stopped with what it started and fails the same way, and a
done install refreshes the hub's installed version (`SessionHub#refresh_installed`) before its `done`.
Worker restarts target every worker older than the version installed now (refreshed the same way)
and publish per-session results. Only one of an install, a worker restart pass and a web restart runs
at a time (409 `update_running`). `POST /api/update/restart_workers` starts the worker pass
by itself. `POST /api/update/restart_web` (409 `restart_unavailable` without a
chi wrapper to exec) schedules WEBrick shutdown only after its response is sent; after the hub and
listener stop, `Server` execs the RubyGems chi wrapper with every flag chi web was started with, as
`RunOptions`' parser recorded them (`RunOptions.web_restart_argv`), but the one-shot `--open` and
`--new-token`. The re-entry (`SAMAGOTCHI_WEB_RESTARTED`, taken out of ENV first by
`Server.take_restart_env!`) skips the first-run update hint, adopts live worker-starter PIDs (workers
themselves are detached), and adopts an exact Tailscale Serve handler. A failed exec, or a restarted
chi web that doesn't start for any reason, turns off only that exact adopted handler.

`Web::AutoUpdate` (`web/auto_update.rb`; its own thread, started and stopped by `Server.start` beside the checker)
is `update.auto: install`. Every 5 minutes (the first step 60 s after start) it looks at `UpdateCheck#available`
and installs it through `UpdateOps#install(wait: true, auto: true)` when the install isn't blocked, no operation
runs, no hub summary has `status: running` or a `pending_question`, and the version isn't in `auto_failed` or
already in the `auto` record (one automatic try per version). Its frames carry `auto: true` (the page: "Automatic
chi update in progress", "(automatic)" in the sheet's title, no restart buttons in the sheet, no toast for a worker pass
unless it fails). A newer chi installed some other way (`AutoUpdate#adopt_installed`: `update.restart: idle`, the same gate, no
available release to install first, none on record for that version) is **adopted** once seen for `SETTLE` (60 s, in
practice the next step, as `chi update` merges the bundles after installing the gem and AutoUpdate doesn't look at its lock): its
record starts at `phase: installed` and the run goes on as below. Ahead of every gate each step calls
`SessionHub#auto_offer_restart` (`auto_offers`, in memory) when a run on record for the newest installed chi is closed with
this chi web still older, or that chi has waited `HELD_FOR` (1 h): the trying goes on, and the page has its buttons back;
`restart_failed` and a failed install call it at once. Its record is `update_check.json`'s `auto`:
`{version, from, at, kept, merged, phase: installed|workers|web|retrying|done|failed, workers: {restarted, left}, detail, pushed}`,
in Ruby the value object `Web::AutoUpdateRecord`, which owns that shape (`from_h`, `to_store`).
With `update.restart: never` the run ends at the install (`chi_notice` `installed`). With `idle` it goes on
(`phase` `installed` → `workers` → `web` → `retrying` → `done`): `UpdateOps#restart_workers(select:)` over the stale workers whose
summary is idle with no question and `updated_at` at least 10 minutes old (`QUIET`; the others are `skipped` rows;
the worker's own atomic refusal still applies); then, with no
turn running, `Server.restart_preflight` (the restart's command with `--version`, 20 s, killed on a timeout; it must
print a chi at least the release) and, if it passes, the record's `phase: web` is written **before**
`UpdateOps#restart_web`. A failed preflight, or a refused restart, publishes `restart_failed` and ends the run
(`failed`). A run at `installed` or `workers` that finds this chi web already on its version (restarted by hand from the
page's offer) goes straight to the finish. `AutoUpdate#stop` waits `STOP_WAIT` (25 s, longer than the preflight's timeout) for its thread, and a
preflight that ends after a stop leads to nothing (no `web`, no exec): the next start takes the run up again. The restarted chi web's AutoUpdate (first step after 5 s) finds `phase: web`, checks it runs the
release, counts the workers once more and publishes `updated`, then `done`, or `retrying` while workers are left. Those are
retried each step until none is left or 24 h (`RETRY_FOR`) have passed since the install, under the same filter, and from
whichever chi web is up (`workers` before the restart, `retrying` after it, and a restart mid-retry reads it from the
record). The time is checked before each pass, so a run always ends. A later pass is `quiet:`: no `chi_update` frames (each
is a sticky toast) unless a worker restarts, and no further `chi_notice`. `retrying` isn't an open phase for the install
gate: a newer release installs under its usual gate, and its record replaces this one, its own passes taking the workers over. A step that raises is logged (`auto_update_failed`) and taken again at the next poll; each one saves the record before it publishes, so the owner hears it once. Results reach the phone as `chi_notice`
hub events (`SessionHub#publish_notice`), see [internals/web-push.md](internals/web-push.md).

The page's scope is in its URL, and the server picks the default: `?dir=<folder>` is that folder's
project (the list, the events stream and a new chat follow it), `?scope=all` every session, and a bare
`/` the start folder's project when that folder is in a repo (`App#index_data_attributes` writes
`data-scope-dir`, which the page reads when the URL has no `?dir`), else every session. The page never
redirects, so the `?token=` trade's 303, a link code's `#code=` and the Home Screen app's `start_url` `/`
all land on the start project; a push opens its session's own project (`/?dir=<root>#/s/<id>`, or
`/?scope=all#/s/<id>` outside a project: no repository or marked folder). `?dir=` beats `?scope=all`. A session created
without a folder starts in the start folder.
Files stay the source of truth and workers don't know the hub. Its watcher is a 1 s tick that
stats the sessions dir (every session writer goes tmp + rename, which bumps the dir's mtime) and
each `<id>/` folder (recap.json, bridge.json, the stopped and archived markers), re-parsing only the files whose mtime or size
moved through `Session.summary_from_file`. Liveness is probed, since a killed owner leaves no
file trace: the owner lock every tick for the sessions the projection believes owned, and every
session every 10 s, so a `kill -9` shows within a second. That 10 s pass (the first scan too) also repairs an
interrupted continue first (`SessionContinue.repair_interrupted`, a search of every session folder), so the session a
crashed continue left archived is back on the page within 10 s. The summary (`Web::SessionSummary`,
shared with `/api/sessions` and the session view; built on the session's `SessionRow`, the one row every list
reads, so the page, `chi sessions list` and `/children` agree on status, liveness, a waiting question and the background tasks that go on (`running_tasks`, from the worker's `work.json`)) carries `owner`, `project_root` and
`bridge_up` (`WorkerLink` answers Live: a worker holds the lock and its sidecar names its pid; the page attaches its stream on it), and
from that sidecar `worker_version` (the chi the worker runs) and `worker_features`
(`Bridge::FEATURES`, what a client may ask of it beyond the routes: `restart`, `task_stop`, `reparent`, `unqueue`, `activity` (`GET /activity`, the busy check a schedule tick asks a live worker),
`delivery`, a worker that queues a message for after the turn; `SessionManager.deliver_turn` and
the attached TUI refuse a queue to a worker without it, which would steer; `turn_ids`, a worker whose running
turn's mark, continue turn and Stop carry the turn's `enqueued_id`, which `chi answer`, `chi send --wait` with no
message and `delegate_result` rely on through `ReplyWait.own_turn` (a wake or reminder turn has one too, worker-minted `wake-…`; a steer's merge is recorded in `input/merged/`, read by `ReplyWait::Poll#follow_merge`); every wait's binding is one `ReplyWait::Target`, built by its caller's constructor). A worker's Bridge snapshot
names its `chi_version` too.
`POST/DELETE /api/sessions` and `/stop` rescan the session before answering (`SessionHub#touch`).
`GET /api/sessions` is the hub's projection too (its sort, paging and total). `Server` always builds
a hub; an `App.new` without one answers both routes `503 no_hub`.

**chi web's routes for the session commands.** chi's session commands (`chi send`, `answer`, `note`, a session's
`context`, `sessions list/stop/restart/archive/unarchive/delete`) run against another machine's sessions through its
chi web (the remote-sessions plan; `SessionAccess::Contract` says which commands and flags may). The page's routes
cover most of it; `Web::SessionAccessRoutes` (`web/session_access_routes.rb`, in `App`'s `ROUTES`) adds the rest, each
calling the `SessionAccess::Local` operation of the same name, so a remote backend maps 1:1 onto them. Every one is
token-gated like the rest (LAN mode: `Authorization: Bearer`), and one that takes an id is a `:session` route (an id
that isn't one, or no such session: 404 `not_found`). Every `ROUTES` row also names who may use it, checked against
the request's `Web::Principal` (`App#principal_for`): `owner`, or `participant` for a route a participant may use too.
A participant (a `Grants` token for one session) may use the page (`GET /`), `GET /api/info`, their session's
show and filtered stream, and their turns and waits, each answered as theirs; every other route is `owner` (Permission below, and the participants routes in
[internals/participants.md](internals/participants.md)); `spec/web/principal_spec.rb` fails on a row without one. How a request flows end to end, which checks run where and the trust
model: [internals/remote-sessions.md](internals/remote-sessions.md).

| Route | Permission | Body / params | Answer | Refusals |
|---|---|---|---|---|
| `GET /api/sessions/resolve?id=` | owner | an id or a unique prefix | 200 `{id}` | 404 `not_found`; 400 `ambiguous_id` with `ids` |
| `GET /api/sessions/summaries` | owner | `dir` (a folder: its project; none: every project), `cwd`, `live=1`, `archived=1`, `tests=0`, `delegates=0` (no delegates or `chi scratch` sessions, counted before `limit`), `sort`, `order`, `limit` | 200: the rows `chi sessions list` prints (`SessionRow#to_summary_h`, its keys in a fixed order: `status`, `live`, `busy`, `owner`, `recap`, `ctx_pct`, `waiting`, `waiting_id`, `running_tasks`, `title`, `preview`, …) | 400 `invalid_dir`, `invalid_cwd` |
| `GET /api/projects?dir=` | owner | optional page-scope folder | 200: project rows (`Web::ProjectList`: the hub's projects plus the start project and current project, even without sessions) with counts, roots, default/current marks; no `dir`: no current project | 400 `invalid_dir`; 503 `no_hub` |
| `POST /api/projects` | owner | `{dir}` (absolute folder; `~` and `~/` expand against the server's home) | 200 `{outcome, root, dir}` (`created`, `already_marked`, or `git`) | 400 `invalid_json`, `invalid_dir`; 422 `above_home`, `write_failed` |
| `POST /api/sessions` (more fields) | owner | `toolkit`, `tools`, `no_tools`, `parent_answers`; `bundles` (names: in the session although config.yml's `bundle.on_demand` leaves them out; an info feature, `on_demand_bundles`); `driver` (`agent:<name>`, the new session's driver); `client_id` (`cli:send`/`cli:answer`/`agent:<name>`: the first line is checked as chi send checks it); `check_vision: true` (images follow) | 201 adds `notice_lines` (what the new conversation says about its model) and `model_warning` (the lines it couldn't save), `parent_answers_warning` (a level looser than config.yml's, capped) and `first_turn_id` (the id the prompt it starts with gets for its turn; null for an `idle` create); with a `first_turn_id`, a wait `token` for that turn (none for an `idle` create) | 400 `invalid_toolkit`, `invalid_parent_answers`, `invalid_bundles`, `invalid_continues` (beside `continues`); 403 `parent_answers_refused`, `parent_continue_refused`; 422 `no_vision` |
| `POST /api/sessions` (answered: any of `reply_for`, `timeout`, `request_id`) | owner | the ask's fields (`prompt`, `timeout`, `client_id`, `request_id`, `reply_for`) and the create's; `dir` optional: else `web.ask_dir` (`Config.get` per create, `StartDir.resolve(from: :ask_config)`), else the start folder. A `request_id` names the session (`SessionInbox.enqueued_id_for("create:" + key)`, `AskCreate::LOCKS` per id): a retry spawns nothing | 201: the ask's answer (as `POST …/ask`'s 200) + `session_id`, `created` (false: a retry's), `notice_lines`, `model_warning`, `parent_answers_warning`; the session spawns idle with the prompt as its preview, then `AskRoutes#run_ask`; records `last` (`Web::LastAsk`) unless a parent's line ([thin-clients.md](thin-clients.md#a-new-session-in-one-call)) | 400 `invalid_ask` (also beside `idle` or `continues`), `invalid_dir` (`web.ask_dir` not a folder), the ask's and the create's 400s, nothing spawned; after the spawn the ask's refusals keep their code and carry `session_id`, `created` |
| `POST /api/sessions/:id/turn`, `POST …/command` (`send_id`, `resend`) | as the route | `send_id`: a UUID the page made for the line; the same id again never runs it twice (`KnownInput`, internals/bridge.md), whichever worker has the session. The sender is part of the id, so a participant can't name the owner's line. `resend: true`: the page sends it by itself after a reload | 202 adds `known: true` and `state` for a line the session has already; a resend of one that waits in a stopped or an archived session: `waits_in` (`stopped`, `archived`), and nothing is started | 400 `bad_send_id`; 409 `enqueued_id_conflict` (other words with that id); a resend: 409 `session_stopped` for a stopped session |
| `POST /api/sessions/:id/turn` (more fields) | owner | `client_id` as above; `check_vision: true` with `images` | as before | 403 `parent_answers_refused`, `parent_continue_refused`; 422 `no_vision`; 409 `link_continued` (`successor_id`) or `transition_busy` while a transition holds the session's lock (every sender: `InboxDelivery::Hold`, internals/session-lifecycle.md) |
| `POST /api/sessions/:id/wait/prepare` | owner | `question_id` (absent: the pending one; `null`: none), `turn`, `created`, `busy` (+ `queue`) | 200 `{session_id, cursor, baseline: {messages, question_id, last_turn}, own_turn, known_turn, running, live, settled, last_turn_id}` (`WaitStart`) | 409 `busy`, `waiting` (`SendCommand::Busy`'s words, and its fields: `question`, `parent_strategy`) |
| `POST /api/sessions/:id/wait` | owner | `cursor`, `baseline`, `turn`, `queued`, `ended_before`, `owner_grace`, `timeout` (capped at 30 s); or `{token, timeout}` (a wait token, `SessionAccess::Exchange::Token`: the answer adds `session_id`, and `token` again while the status is `timeout`; with the token's `reply_for`, a turn that forwarded its message answers as on `…/ask`; a token beside the other fields, another session's, one that isn't one or a participant's: 400 `invalid_wait`) | 200: `ReplyWait::Result`'s fields (`status`: `done`, `waiting_for_answer`, `no_reply`, `error`, `stopped`, `worker_gone`, or `timeout`: ask again; `text`, `file`, `question` as `PendingQuestion#to_file`, `outcome`, `limit`, `error_kind`, `retryable`, `cancel_reason`, `stopped_by`, `kept_steps`, `turn_id`, `origin`; never the session) and `parent_strategy` `{name, allowed, origin}` (`ParentReport.strategy_for`, this server's config.yml) | 400 `invalid_wait`; 503 `server_stopping` |
| `POST /api/sessions/:id/ask` | owner | `:id` may be `last` (`Web::LastAsk.target`: the session the owner's last answered ask or answered create went to, kept in `last_ask.json` beside the sessions folder, following continues, and a message that session forwarded since (`LastForward`, `last_forward.json`), but not for a `request_id` it ran; a `request_id` sent to `last` before: the session it went to then; gone or archived with no successor: the newest not scratch, delegate, `driver`, test run or archived; none: 404 `not_found`; a participant's: 404 at the gate; no `…/last/wait`); `prompt` (16 KiB), `timeout` (default and most 30 s), `queue` (default `true`: a running session queues it as its own turn; `false` refuses it), `client_id` (absent: `web:unnamed`; `cli:send`'s `/more yes` goes in as `cli:answer` and is parent-gated as on `…/turn`), `request_id` (optional, 1-128 printable ASCII, messages only: a retry with it answers the first ask's turn, `SessionInbox.enqueued_id_for`) | 200: the wait's fields + `session_id` (where it ran), `asked` (the id given, when another link ran it), `token` when the status is `timeout`, `request_id` echoed when given; 200 `{status: command, session_id}` for a session command (`/more yes` with an offer standing answers the continued turn's fields instead). With `reply_for`, a turn that forwarded its message (`ForwardedTurn`) answers status `timeout` with `text`, the target's `session_id`, `turn_id` and `token`, and `forwarded_from` (`Web::AskFollow`, feature `ask_follow`). To `last` with `reply_for`, the words answer the question the newest answer carried (`Web::AskAnswer`, feature `ask_last_answers`): what comes next, as `/wait` on a token answers. The whole call answers within `AskRoutes::ASK_MAX_SECONDS` (35) (`Web::AskRoutes`, `SessionAccess::Ask`, [thin-clients.md](thin-clients.md)) | 404 `not_found`; 400 `ambiguous_id`, `missing_fields`, `invalid_prompt`, `local_command`, `invalid_ask` (also a `request_id` on a session command); 403 `parent_continue_refused`, `parent_answers_refused`; 409 `busy`, `waiting` (neutral words, Busy's fields; to `last` with `reply_for` the `detail` is the question), `question_not_pending` (the question the words were for is no longer open), `continuing`, `owned_by_tui`, `enqueued_id_conflict` (the same `request_id`, another prompt, a turn the session no longer names but the worker remembers), the turn route's delivery refusals (`queue_unavailable`, …); 504 `worker_timeout`; 503 `server_stopping` |
| `POST /api/mcp` (`GET`, `DELETE`) | owner | one JSON-RPC message of MCP (112 KiB: a 16 KiB prompt JSON-escaped), either revision: the current one with `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` headers matching the body, the earlier one with the `Mcp-Session-Id` its `initialize` handed out (and an `MCP-Protocol-Version`, if any, that chi serves) | 200 the JSON-RPC answer (a tool's refusal is a result with `isError`), 202 for a notification; `GET` 405 (`Allow: POST, DELETE`, no stream), `DELETE` 200. Each call within `McpServer::Tools::SLICE` (25 s) (`Web::McpRoute`, `McpServer::Http`, [mcp-server.md](mcp-server.md)) | 400 `-32020` (headers unlike the body), `-32022` (an unsupported revision), `-32700` (not JSON or not UTF-8; with the request's id when one can be read)/`-32600` (not an object: a batch is one), `Missing session ID`, an unsupported legacy `MCP-Protocol-Version`; 404 `-32601`; the gate's 401 adds `WWW-Authenticate: Bearer` here |
| `POST /api/sessions/:id/answer` (`wait`) | owner | `wait: N` (seconds, at most 30) beside `id`, `selected`, `freeform` | 200 `{status: answered, session_id, id, reply: {the wait's fields, token while it is timeout}}`; a question answered elsewhere first: 200 `{status: not_pending, answered_here: false, …, reply}` (as `chi answer` still waits); a wait that fails after the answer went in: 200 with that `status` and `wait_error` `{error: server_stopping \| not_found \| wait_failed, detail}` in place of `reply`; without `wait` every answer is as before | 400 `invalid_wait`; 404 |
| `POST /api/sessions/:id/notes` | owner | `text`, `source` (default `cli`, never `broadcast`) | 200 `{status: queued \| waits, session_id, queued}` (`NoteDelivery`) | 409 `owned_by_tui` (`status: refused`); 400 `note_rejected`, `missing_fields`, `invalid_source` |
| `POST /api/sessions/:id/context` (more bodies) | owner | `{name, push: true, why, hint}` or `{name, cmd, every, why, hint}` beside the page's `{url, why, hint}`; `added_by` `cli`/`agent` (else `web`); `movable` (any body) | 201 `{status: attached, name, movable}` | 400 `invalid_source`; 409 `exists` |
| `POST /api/sessions/:id/context/:name/push` | owner | `text`, `summary`, `wake`, `hint` (a source's JSON output, checked the same way) | 200 `{status: pushed, name, before, revision, changed}` | 404 `not_found`; 409 `not_push`; 410 `context_continued` (`next_id`, `in_flight` while its continue runs); 423 `context_busy` (another change holds its transition lock); 400 `invalid_text` |
| `GET /api/sessions/:id/peers` | owner | | 200 `{peers: [{name, label, paired_at, from, address, can_send, messages, exchanges}]}`: one row per mailbox folder, its newest 20 messages with their receipts and `words`, last 20 joined exchanges, newest first; no text; files only ([internals/peers.md](internals/peers.md)) | 404 `not_found` |
| `GET /api/sessions/:id/peers/:name/messages/:serial` | owner | | 200 the message (its text) and its receipt | 404 `no_message`; 400 `invalid_peer` |
| `DELETE /api/sessions/:id/peers/:name` | owner | | 200 `{unpaired, forwarded_to}`: the pairing ends (a continued session's live link's too, named), its messages stay | 400 `invalid_peer` |
| `POST /api/sessions/:id/peers/:name/pair`, `…/say` | owner | pair: `address`, `from`; say: `text`, `summary`, `wake`, `re`, `wait` (≤ 30: the server waits for the receipt) | pair 200 `{status: paired, link, forwarded_to}` (a continued session's live link it paired); say 200 `PeerSay` (`forwarded_to` likewise) and its `line` | 409 refused (`continued` + `next_id` and `in_flight` while its continue runs, `busy` (a say adds `detail`), `old_worker`, …, the same shape); 400 bad name, text or wait |
| `DELETE /api/sessions/:id/context/:name?own=1` | owner | | 200 `{status: detached}`: the session's own only | 409 `project_source` (chi context rm's words); 404 |
| `POST /api/sessions/:id/stop` | owner | `wait?` (seconds, capped at `SessionManager::STOP_WAIT`, 10: `chi --remote NAME sessions stop` sends it) | 200 `{status: stopped, session_id, released}`: `released`, whether the worker let go within the wait (without one `STOP_WAIT_SECONDS`, 2 s: the page's Stop) | 409 `owned_by_tui` |
| `DELETE /api/sessions/:id?force=` | owner | `force=true` stops a live worker first (the page sends it) | as before | 409 `worker_running` without it |
| `GET /api/sessions/:id?brief=1` | participant (theirs: title, status, participants) | | 200 `{brief, session: {id, status (the file's), title, display_title, project_root, project_id, working_directory, model_name, model_typed, parent_answers, owner}, pending_question}` (the file's; no messages): `Remote#show` | 404 |
| `POST /api/sessions/:id/turn` (its 202) | owner | | the ack with `via`: `bridge` or `file` (the input file: a remote `chi send --wait` follows that turn) | |
| `GET /api/sessions/:id/context`, `…/context/:name` | owner | | 200 `{session_id, sources, can_add_url, chips}`: a row per source the session sees (`name`, `scope`, `kind`, `every_seconds`, `why`, `hint`, `summary`, `error`, `fetched_at`, `has_text`, `muted`, `unread`, `provider`: the bundle that made it or null, `group`: that bundle's `context_group:` label or null, read once per bundle per request), never a command; `chips`: the bundles' own chips (`ctx.chips`, the session's `chips.json`, `Web::PluginChipRows`: `{key: "chip:<bundle>/<name>", bundle, name, label, state, dot, title, at, body_html, actions}`, a bundle that isn't usable now left out, no worker needed); `…/:name` one row with its `text` | 404 `context_missing` |
| `GET /api/sessions/:id/context?full=1`, `…/context/:name?full=1` | owner | | each row with `source` (`Source#to_h`, its command too; the page's rows never carry one), `snapshot` (`Snapshot#to_h`, no text) and `shadowed`, shadowed project sources included | |
| `POST /api/sessions/:id/wake` | owner | `wait` (seconds, default and most 10: `WAKE_MAX_WAIT`) | 200 `{session_id, woke, worker: {epoch, started_at, version, features}, model_name, default_model, parent_strategy, installed}`: the live worker as is (`woke: false`), else resumed and its Bridge waited for (`Local#wake`); `default_model` and `installed` are this machine's | 409 `owned_by_tui`, `scratch` (`Session::SCRATCH_REFUSED`); 504 `worker_timeout` (`LaunchMode::BRIDGE_LATE`); 400 `invalid_wait`; 404 |
| `GET /api/sessions/:id/worker` | owner | | 200 `{session_id, live, stopped, owner: worker \| tui \| null, worker: {epoch, started_at, version, features} \| null, default_model, parent_strategy}` (`Local#worker`; never starts one; `default_model` is this machine's) | 404 |
| `POST /api/sessions/:id/exit` | owner | `client_id` (passed on only when it is an attached TUI's, `tui:…`; any other is dropped), `delete` | 200 the worker's `{status: exiting, session_id, discard}` (`BridgeClient#request_exit`; never wakes one) | 409 `held` with the worker's `{status, reason, tasks, hint}`; 503 `not_live`; 501 `not_supported`; 504 `worker_timeout` |
| `POST /api/sessions/:id/recap` | owner | | 200 the worker's `{enabled, saved, request, min_user_turns, session_off}` (`BridgeClient#request_recap`) | 503, 501, 504 as every relay |
| `GET /api/sessions/:id/stats` | owner | | 200 `{session_id, metrics, text}`: the worker's stats, its state's metrics for a worker from before the stats route, and the terminal's `/stats` text for them, made by chi web (the page's `/stats`); with no worker, the saved `analytics.json`'s, and the text says so (`metrics` null without the file); starts no worker | 503 `not_live` (a worker that starts, leaves or just went); 504 `worker_timeout`; 502 `bridge_secret` or `bridge_error` |
| `GET /api/sessions/:id/children/counts` | owner | | 200 `{running, waiting, unreported}` (`ChildrenStatus.counts`, the delegates' files here) | 404 |
| `GET /api/sessions/:id/turns/:turn_id/records` | owner | | 200 `{tool_records: […], turn_record: {…} \| null}` (`SessionMetrics.saved_tool_records` / `saved_turn_record`, as saved) | 400 `invalid_turn_id`; 404 |
| `POST /api/sessions/:id/turn` (`no_interrupt`) | owner | `no_interrupt: true`: the turn runs with the raised iteration limit (`SessionManager.deliver_turn(no_interrupt:)`, to the Bridge or the input file) | as before | |
| `POST /api/sessions/:id/command` (its 503), `POST …/edits` | owner | | | 503 `not_live`: nothing queues a command or an edit. chi web starts the worker and waits up to 10 s (`App::BRIDGE_WAIT_TIMEOUT`); `detail` says that it was not run (a command with a `send_id`: that this isn't known, an earlier try may have got there, and that sent again unchanged it won't run twice) and whether the worker is still starting or stopping, or that there is none (`App#worker_late`) |
| `POST /api/sessions/:id/command` (its 501) | owner | | | 501 `not_supported` for a builtin the worker lacks adds `command` (`"/title"`) and `message` |
| `GET`/`POST`/`DELETE /api/sessions/:id/participants`, `GET`/`DELETE /api/participants` | owner | `chi share`'s (`name`, `kind`, `ttl`; `?id=p_…`) | the grants, never a token but POST's own once ([internals/participants.md](internals/participants.md)) | 400 `invalid_participant`; 404; 409 `grants_unwritable` (the store doesn't read: its words, which a remote `chi share` prints as a local one does) |

`GET /api/info` names the feature `session_commands` (`SessionAccessRoutes::FEATURE`): `SessionAccess::Remote` asks it
once before its first request, and a chi web without it (or `serve_static`'s 404 for a path no route takes) is "remote NAME runs chi X, too
old for this command through --remote: update chi there (chi update)". The feature `remote_attach`
(`SessionAccessRoutes::ATTACH_FEATURE`) names the routes a remote attached TUI needs: wake, worker, exit, recap, stats,
children counts and a turn's records. Their refusals carry `{error, detail, message}`.

`POST …/answer` passes on `client_id` only when it is chi answer's (`cli:answer`), so the worker holds the answer to
its `guardrails.parent_answers`; any other is dropped, so a forwarded id can only tighten. The worker's 403
`parent_answer_refused` (with `reason`) and a dismissal's 409 `not_dismissable` pass through; a 408 (the worker read it
past its deadline) is sent once more, as `SessionAccess::Local#answer` does, and a second is `504 worker_timeout`.

A refusal an exception raises carries, next to `error` and `detail` (the page's words), `message` (the exception's own,
verbatim) and the fields its class is built from, so a remote client raises the same class with the same text:
`owned_by_tui` (`session_id`), `worker_running`/`still_stopping`/`transition_held` (`DeleteRefused`: `session_id`, `reason`), `busy`/
`scratch` (`ArchiveRefused`: `session_id`, `reason`, `busy_id`; reason `transition_held`'s `message` names the holder), a stop's
`stop_held` (`SessionTransition::Busy`: `session_id`, `kind`, `successor_id`), a restart's `held`/`not_running`/`unsupported`/
`failed` (`RestartRefused`: `session_id`, `reason`, `version`), a continue's `continued`/`open_children`/`folder_gone`/`transition_busy`/`undo_pending`
(`SessionContinue::Refused`: `session_id`, `reason`, `ids`; `transition_busy`'s `message` names the holder, `undo_pending`'s the error) and `ambiguous_id` (`Session::AmbiguousId`: `ids`).
A session an id names none of is `404 not_found` with `Session::NotFound`'s words (`no session X`, `#session_not_found`):
every lookup goes through `Session.resolve!` (an id or a unique prefix), and every surface shows that one message.

## Model loops and adapters

A model ref (`--model`, `/model`, `default.model`, an alias's target) is parsed
by one pure resolver, `ModelRef.parse` (host prefix, alias), given the configured
hosts and aliases; `HostRegistry` (one per process for commands and chi web:
`HostRegistry.current`) routes a name that names no host (its model index after
`/models`) and builds the `ModelTarget`.

Engine picks the loop from the effective model's host: `EffectiveModel.of` resolves it (`HostRegistry#resolve`)
on every read, never kept, since config.yml and a model listing can move it without a `/model`
([internals/engine.md](internals/engine.md), "EffectiveModel"):

| Loop | Class | Host | Talks through |
|---|---|---|---|
| Raw prompt | `KernelLoop`, wrapped by `LLM::NativeBackend` | no `api:`, or `llama_cpp` | `Client` (llama.cpp `/completion`), chi's own Gemma/Qwen prompt and tool-call parsing |
| Chat | `LLM::ChatLoop` | `api: openai` | `LLM::OpenAIChat` (`/v1/chat/completions`, streamed, native tool calls) |
| Chat | `LLM::ChatLoop` | `api: anthropic` | `LLM::AnthropicMessages` (`/v1/messages`, streamed SSE, native `tool_use`) |

Both return an `LLM::ModelResult` and emit the same stream events; tool calls in
both go through `ToolRunner` (events, hooks, veto, output cap) and
`ToolHost#dispatch_tool_call`, given the turn's `TurnContext` as an argument. Every format's built-in calls (Gemma, Qwen,
chat `tool_calls`) are built by one table, `Tools::BuiltinCalls`, from the
parsed `{name, args}` (derived from `TOOL_SCHEMAS`), so a call looks the same to
hooks and tools whichever model made it. Both loops' `generation_chunk` carries
`thinking:`, `text:`, `content:` and the provider's `payload:` (the Bridge projects it for its
clients: `text`, `thinking`, `tool_call` and chi's `counts`, no `payload` or `content`; see the
Bridge's stream above): the chat loop's thinking is the
server's `reasoning_content`; the raw-prompt loop splits each generation's
stream with a fresh `ThoughtStreamSplitter`, seeded with the prompt's prefill (Qwen's `<think>` and Gemma's
`<|channel>thought … <channel|>` are thinking, tool-call bodies are dropped
from `text:`; a saved step's text, as the web history and the attached terminal's join show it,
drops both too: `OutputFormatter.strip_markup`). The chat loop's model turns keep their `tool_calls` and tool results their `tool_call_id`,
so later requests and resumed sessions pair them, and their reasoning (`thinking:`), which goes back as
`reasoning_content` on the running turn's replies (`reasoning_history`; a step-limit Continue's
turn goes on from the run it resumes, `reasoning_since:`). It has its own system prompt
(no raw-prompt tool declarations; the tools go as JSON schemas).

`Engine#build_stream_event_handler` (`EventFanout`'s, which the Engine forwards
to) is the one seam both loops' streams pass through: with a
`:generation_progress` hook registered it feeds a `Hooks::StreamWatch` each
chunk's thinking and text after the UIs had it. A
hook's `stop_generation` cancels the generation's own controller (a child of
the turn's, `CancellationController#generation`), and each loop takes the cut
as an empty answer and asks again.

Both loops keep one `EmptyAnswerRetry` per turn (the `retry.empty_answer`
budget, the hidden nudge, the retry's sampling), and both end each
generation's `:generation_completed` with a `finish_reason`: the chat host's
own, or for the raw-prompt loop what `Client.finish_reason_from`
reads from the stream's last payload (llama.cpp `/completion`'s `stop_type`:
`limit` is `length`, `eos` and a stop word are `stop`). An empty answer with a `length` stop and the context 90 % full or
more is not asked again (a full window, not a thinking loop); with no finish
reason it is. Both also keep one `ContextStatus` per turn: before each request
it estimates how full the window is (the server's last count plus what the turn
appended since), emits `:context_status` on every request (so the web and the
attached TUI get a fresh number each time), and on a rise past the second
threshold puts the model's own `[CONTEXT: …]` line on the tail as a system
message (docs/internals/context-telemetry.md).

**Adapters.** `Client` (raw-prompt servers), `LLM::OpenAIChat` and `LLM::AnthropicMessages` (one per host,
`HostRegistry#adapter_for`, built by `LLM::Adapters` from the host's api) share
`LLM::HTTP`: timeouts, TLS for https, a line reader for streamed bodies, the retry loop (`retry.*`; network errors, 429 and
500/502/503/504/529, honouring `Retry-After`; never after a stream has produced
output; a refused connection and a TLS handshake that can't work, `LLM::TLSError`, fail at once) and cancel. Cancel closes the in-flight socket from the
`CancellationController` listener, so it works on any thread.

`LLM::AnthropicMessages` talks Anthropic's Messages API (`POST {root}/v1/messages`) for the same chat loop:
ChatLoop builds the same OpenAI-shaped wire messages for every chat host, and the adapter translates them
(`LLM::AnthropicWire`: the head system message becomes the top-level `system` blocks, tool calls `tool_use` blocks,
tool messages `tool_result` blocks in one user message, image parts `image` blocks, later system messages user
text; empty text blocks are never sent). Its answer (`LLM::AnthropicAssembly`) is a `ChatResponse` whose
`provider_content` holds the content blocks as received, which ChatLoop saves on the model entry as
`anthropic_content` (string keys, so a resumed session sends the same bytes) and sends back verbatim when the
adapter `replays_content?` (only for entries whose calls are all paired, never for an interrupted one; earlier
entries' thinking blocks left out under `reasoning_history: turn`) (thinking blocks
need their signature and their order among text and `tool_use`). Usage is normalized to the OpenAI shape the rest
of chi reads (the prompt is input + cache reads + cache writes), stop reasons to the loop's finish reasons
(`max_tokens` → `length`, `tool_use` → `tool_calls`, `end_turn` → `stop`). A stream is read by content-block index
from the `data:` lines alone (`event:` lines are not needed); `message_start` / `message_delta` events reach
`on_delta` with that normalized `usage`, pings not at all, and a block's start or delta counts as shown for the
first-token and stream-idle limits (`message_delta` and `message_stop` restart the idle clock without counting). Both adapters share their model-list cache (`LLM::ModelListing`) and their HTTP plumbing
(`LLM::AdapterCommon`: timeouts, the paged model list, the SSE line loop, JSON errors). A host's `dialect:`
(`LLM::Dialect`, `fireworks`) changes the auth header, the thinking `display`, the cache breakpoints and a session
header; [internals/anthropic.md](internals/anthropic.md) covers the adapter.

**Errors.** A failed request raises an `LLM::ProviderError` of one kind:
`ConnectionError` (`RetryExhausted`), `RateLimited` (`CreditsHeld`: a 402 about
credit held by in-flight requests, retried after 20 s), `OutOfCredits` (any other
402), `ServerError`, `AuthError`, `BadRequest` (`context_overflow?`) or `ProtocolError`. Engine keeps the turn's
conversation (the prompt plus completed tool iterations) and emits
`:turn_failed` with `error_kind:`, `retryable:`, `host:` and a one-line
`summary:`, which the attached TUI, a one-shot's stderr and the web show. Any other error
is chi's own (`TurnEndings.chi_error?`): `error_kind: chi_error` and the summary "chi error:
<message> (<Class>); details in samagotchi.log", unless it tells the user what to change
(`UserError`: an image the turn can't use, no model), whose message is the line.

**Usage and models.** A turn's token counts are `SessionMetrics`', read from the
stream events (server counts, else a chars/4 estimate). Model lists are `LLM::ModelInfo`
(`HostRegistry#list_all_models`); the context window comes from the running
server (`/props`), then the host's model list, then config.

**Keys.** A host's API key comes from the environment variable its
`api_key_env:` names, else, on macOS, the login Keychain's item for that name (`HostKeys`, read through
`/usr/bin/security` with a deadline; hits cached per process; `SAMAGOTCHI_KEYCHAIN=off` skips it); it never
reaches config.yml, `chi self`, logs or events.

## Other components

A map of the parts the overview above doesn't name (paths under `lib/samagotchi/`):

| Component | Main file(s) | What it is |
|---|---|---|
| Worker | `worker.rb` (`worker_boot.rb`, `worker_idle_exit.rb`, `worker_inbound.rb`, `worker_signals.rb`, `worker_wakes.rb`, `worker_task_wakes.rb`, `task_watch.rb`, `worker_participant_gate.rb`, `worker_exit_claim.rb`) | A session's background process: builds the `Engine` and `Bridge`, runs queued turns and the wake turns nobody typed (delegate reports, a background task that finished unseen: [Finish wake](internals/background-tasks.md#finish-wake), attached context), exits when idle. A spawned one traps TERM, HUP and INT (`WorkerSignals`, installed by `WorkerBoot.run_session_loop` when `SAMAGOTCHI_WORKER_PROCESS=1`): the running turn stops as a Stop with reason `signal`, is saved, and the worker leaves (`:signal`, exit 0; a new worker only for input already queued). A running turn is checkpointed at its iteration boundaries (`TurnCheckpoint`, the `interrupted_turn` mark), and the next worker settles a turn its predecessor died in (`TurnCheckpoint.settle`). The session is saved from the turn's thread, Bridge threads and a signal's thread; `Session#save` takes a per-session lock around its snapshot and write, so an older snapshot never lands over a newer one. `WorkerParticipantGate` is the one seat for "may this participant act" (a queued turn as it starts, the drain, the mid-turn stop, the Continue: [internals/participants.md](internals/participants.md)); `WorkerExitClaim` is the exit claim (`POST /exit`): one lock for the kind being taken and the exit taken. Threads: the gate is loop-thread only (a turn runs on the loop; no lock), the claim is safe from any thread (its own mutex, taken after the event lock). The concerns are `include`d parts in `lib/samagotchi/worker/` (`Worker::LeavePart`: exit, leave and teardown; `Worker::WakeTurnsPart`: the turns nobody typed; `Worker::StartupPart`: the start-up settle; `Worker::SignalGracePart`: a signal's grace; `Worker::ScratchPart`: a scratch worker whose terminal left; `Worker::ChildSidePart`: a delegate child's rings, Verify fresh verdicts; `Worker::CommandQueuePart`: session commands between turns; `Worker::BlockFixesPart`: a failed block's fix, written between turns; `Worker::SendersPart`: who a turn's input came from; `Worker::MailPart`: peer mail; `Worker::TurnDrainPart`: the mid-turn steering drain). `worker.rb` keeps the loop, the wiring and the prompt turns. They share Worker's ivars, and each header says what it writes and reads. |
| Session lifecycle | `session_manager/`, `worker_boot.rb`, the session sidecar files | Marker writers, derived states, lock order, crash repair and the known open windows are mapped in [Session lifecycle](internals/session-lifecycle.md). |
| Config | `config.rb`, `config/restart_watch.rb` | Every setting as an `Entry`: env, config.yml and CLI layers ([configuration.md](configuration.md)); the notice a worker or chi web gets when config.yml changes a setting it reads only at its start. With `log.rb` it is the bottom layer: nothing it references reaches back to it, so `hosts:` and `models:` entries parse next to their types (`HostConfig.all`, `ModelSettings.all`). |
| Paths | `paths.rb` (`Paths`) | The XDG base dirs chi's files live under, read from the env on every call: `Paths.state_home` (`$XDG_STATE_HOME`, else `~/.local/state`) and `Paths.config_home` (`$XDG_CONFIG_HOME`, else `~/.config`), both defaults under `Dir.home`; a blank variable counts as unset, a relative one is made absolute from the current directory. `Paths.tilde` shows a path with `~` for the home folder. `SessionManager` hands a spawned worker the spawner's `XDG_STATE_HOME` / `XDG_CONFIG_HOME`, when set, made absolute, so a relative one isn't read from the session's folder. |
| MemoryBundle | `memory_bundle.rb`, `memory_bundle/{installer,builder,provenance,uninstaller,status}.rb` (`Installer`, `Builder`, `Provenance`…) | Installing, upgrading, building and removing bundles of memories, rules, plugins and scripts ([internals/bundles.md](internals/bundles.md)). |
| Installed bundles | `installed_bundles.rb`, `installed_bundles/{record,manifest,dir,sha,plugin_ref,bundle_hook}.rb` (`InstalledBundles`, `Record`, `Manifest`, `Dir`, `Sha`, `PluginRef`, `BundleHook`) | What is installed, as the runtime reads it: the records, their manifests, one bundle's folder, the shas its files are checked against (`BundleHook`: an older record's retired class-file hook). `bundle_manifest.rb` (`BundleManifest`) is the `manifest.yml` format. |
| Bundle authoring | `bundle_command.rb` (`BundleCommand`), `bundle_command/{scaffold,check,test_run}.rb`, `bundle_command/try/{run,sandbox,trace}.rb`, `testing.rb` + `testing/` (the test kit) | `chi bundle new`, `check`, `test` and `try`, and the kit a bundle's tests load it with ([bundle-authoring.md](bundle-authoring.md), [internals/bundles.md](internals/bundles.md)). |
| Session file | `session.rb` (`Session`, `Session::FIELDS`), `session_listing.rb` (`SessionListing`: lightweight listings and summaries), `session_field.rb` (`SessionField`), `session_paths.rb` (`SessionPaths`), `session_setup.rb` (`SessionSetup`) | A session's `<uuid>.json`: one `SessionField` row per key (default, cast, what the file gets; the codec on its type), from which `Session.new`, `.from_h` and `#to_h` are built; `SessionPaths` is where the file and the session's dir are and the id rule, a leaf `Session` extends (so `ArchiveStore` and `ContextSources` name no `Session` constant; both still require session.rb at load); `SessionSetup` the settings a fork and a continue carry (`.of`), applied by member name; every new-session request (chi's run flags, the one-shot, `chi send --new`, chi web's create) builds its setup with `SessionSetup.from_request`, and `spec/session_setup_entrypoints_spec.rb` holds each entrypoint's cell for each member. See [sessions.md](sessions.md#session-file). |
| Session config (`--set`) | `session_config.rb` (`SessionConfig`, `SessionConfig::Settings`) | A session's own settings as one value (`Session#settings`, `SessionSetup#settings`): `core`, the `--set KEY=VALUE` values of the core keys marked `session: true` (`Config::Entry`), typed by `Config.coerce!` and read first through `Config.get(key, session:)` (`RecapSetup`; `Engine#session=` rebuilds the recap job, `IdleScheduler#replace_job`), file key `config_settings`; `bundles`, the `--set BUNDLE.KEY=VALUE` values, checked against the manifest's `session_settings:`, laid over `bundles: <name>:` in `ctx.settings` ([plugins.md](plugins.md)), file key `bundle_settings`. `SessionConfig.clash` refuses a bundle setting named like a core one (install, `chi bundle check`). See [configuration.md](configuration.md#per-session-settings). |
| Plugin API | `plugin/api.rb` (`Plugin::Api`), `plugin/tool_spec.rb` (`Plugin::ToolSpec`: a checked tool declaration, how it is registered), `plugin/loader.rb`, `plugin/context.rb` (`ctx`), `plugin/http.rb` + `plugin/http_transport.rb` (`ctx.http`), `plugin/http_stream.rb` (`ctx.http.stream`) + `plugin/sse_reader.rb`, `plugin/http_errors.rb`, `plugin/secrets.rb` (`Plugin::Secrets`, `ctx.secrets`) + `plugin/sign_in.rb` (`Plugin::SignIn`, `ctx.sign_in`), `plugin/card.rb` (`Plugin::Card`) | What a bundle's plugin registers: tools, commands, annotation actions, hooks, services, toolkits, peer sources; what its handlers get as `ctx` ([plugins.md](plugins.md)). |
| Peer bundles' base | `plugin/peer.rb` (`Plugin::Peer`), `plugin/peers.rb` (`ctx.peers`) | What claude-peer and codex-peer share (the send and read tools, the command, the cards, payloads); each bundle's subclass sets its strings and transport ([bundles.md](bundles.md#the-claude-peer-bundle)). |
| Peers | `peer_mailbox.rb` (`PeerMailbox`: the peer's side, `mailbox/<id>/<peer>/`), `peer_receipts.rb` (`PeerReceipts`: chi's side), `peer_registry.rb` (`chi.peer`), `peer_note.rb`, `peer_pair_note.rb` (`PeerPairNote`: pairing and unpairing context notes), `peer_say.rb`, `peer_command.rb` (`chi peer`), `peer_roster.rb`, `peer_continue.rb`, `worker_inbound/mail.rb` (`absorb_mail`), `web/peer_routes.rb` | A peer agent's messages: one file each, taken by the worker in order as its notes, a receipt each, the say's line ([internals/peers.md](internals/peers.md)). |
| Shipped bundles | `bundles/` (`mcp`, `github-pr`, `loop-guard`, `skills`, `source-links`, …) | Bundles that ship with chi. |
| Hooks | `hooks/registry.rb` (`Hooks::Registry`), `hooks/loader.rb`, `hook_routes.rb` (`HookRoutes`), `event_routes.rb` (`EventRoutes`) | Hook registration and dispatch; what a hook or plugin does beyond reading its event (notice, question, stop, steer) routed to the UIs (cards and notices through one set of routes) ([hooks.md](hooks.md)). |
| Guardrails | `guardrails.rb`, `guardrails/shell_lex.rb`, `guardrails/data_readers.rb`, `guardrails/rules.rb`, `guardrails/protected_paths.rb`, `guardrails/parent_policy.rb` + `guardrails/parent_approvals.rb`, `guardrail_wiring.rb` | The gate before every tool call: shell lexing (and the commands that only read a heredoc as data), YAML rules, the core checks on chi's own files, approvals, what a parent agent may answer (`guardrails.parent_answers`) ([guardrails.md](guardrails.md)). |
| System 1 | `system_one.rb`, `system_one/` (`SystemOne::Client`, `Recording`, `Runs`, `ApprovalQuestion`, `Log`, `Record`, `SelfProtect`, `Similar`, the backends), `guardrail_wiring.rb` (`GuardrailWiring#request_approval`), `guardrails_command.rb` (`chi guardrails replay`) | The approval judge: a model's `p` for each ask, logged to `judgments.jsonl` with the user's answer; in `on` mode an ask on a listed rule with a clean record is allowed once without the user. Labelled by `/guardrails wrong` (`SessionCommands`) and the web's **should have asked** (the Bridge's `POST guardrails/wrong`) ([guardrails.md](guardrails.md#system-1-experimental)). Every core ask goes through `SystemOne::Recording`, saved as a run under `<state dir>/system_one/runs/` (`Runs`, `RunsStore`, `ApprovalLabel`, `judgments_command.rb`: [system-one.md](system-one.md)). |
| Delegation | `tools/delegate.rb`, `tools/delegate_result.rb`, `tools/delegate_wait.rb`, `child_reports.rb`, `tools/delegate_relay.rb`, `relay_desk.rb`, `relay_verifier.rb`, `relay_watcher.rb` | Child sessions a session starts and waits on, and their approval relay ([sessions.md](sessions.md#delegating)). |
| send / broadcast | `send_command.rb` (`SendCommand`), `broadcast_command.rb` (`BroadcastCommand`), `broadcast/` | `chi send` and `chi broadcast` ([broadcast.md](broadcast.md), [sub-agent.md](sub-agent.md)). |
| Worker link | `worker_link.rb` (`WorkerLink`: `Live`, `Starting`, `Leaving`, `Skew`, `Stale`, `None`), `worker_sidecar.rb` (`WorkerSidecar`) | Whether a session's worker can be reached and the client for it: every Bridge client asks `WorkerLink.resolve` / `.client` / `.await` (*Worker link* above); `WorkerSidecar` is the `bridge.json` it reads. |
| Session access | `session_access.rb` (`SessionAccess`: `NewSession`, `SetupWords`, `WaitStart`, `SessionView`, `Created`, `ContextEntry`, `ContextPush`, the errors `RemoteFailed`, `RemoteTooOld`, `Refused`, `BadRequest`), `session_access/local.rb` (`SessionAccess::Local`), `session_access/remote.rb` (`SessionAccess::Remote`), `session_access/http_transport.rb`, `session_access/web_bridge_client.rb` (`SessionAccess::WebBridgeClient`, a remote attach's worker through chi web), `session_access/dispatch.rb` (`SessionAccess::Dispatch`), `session_access/contract.rb` (`SessionAccess::Contract`), `remotes.rb` (`Remotes`), `remote_command.rb` (`chi remote`), `web/session_access_routes.rb` (`Web::SessionAccessRoutes`), `session_access/exchange.rb` (`SessionAccess::Exchange`: the stateless pieces of a send and its wait, for chi send, chi answer and the ask), `session_access/exchange/token.rb` (`Exchange::Token`: a wait as one string), `session_access/ask.rb` (`SessionAccess::Ask`: one message in, its answer out), `web/ask_routes.rb` (`Web::AskRoutes`: the thin-client routes) | The seam between the session commands and where the sessions live: `Local` is this machine's (the `SessionManager`, `ReplyWait`, `NoteDelivery`, `ContextSources` and Bridge calls the commands made); `Remote` is another machine's, the same methods as requests to its chi web's routes of the same name (Bearer token, `HTTPTransport`), results as Local's value objects and refusals as the classes Local's callees raise, built from the fields chi web sends; waits and prefixes run on the server, a wait asked again per 30 s slice. `Dispatch` is bin/chi's front for `--remote NAME` / `CHI_REMOTE` (taken off before the subcommand lookup): it refuses what the contract table lists `local_only` (exit 2, one message) and runs the command with a `Remote` on the `Remotes` entry (`$XDG_CONFIG_HOME/samagotchi/remotes.yml`, 0600). chi web's routes answer from `Local` (*chi web's routes for the session commands* above). Checks that read this machine's config or files (vision, parent answers, the cwd's project, `SAMAGOTCHI_PARENT_SESSION`) stay in the commands and are skipped under a `Remote`, where chi web's create, turn and wait routes run the vision, parent-answers and busy checks with the server's config and the worker checks a parent's answer. See [internals/remote-sessions.md](internals/remote-sessions.md). |
| Idle work | `idle_scheduler.rb` (`IdleScheduler`), `idle_recap.rb` (`IdleRecap`), `idle_reminders.rb` | One poller for an idle session's recap and reminders. |
| Attached context | `context_sources.rb` (`ContextSources`), `context_poller.rb`, `context_absorber.rb`, `context_candidates.rb` (`ContextCandidates`: proposed sources, attached on the owner's mention at a turn's start, before the worker's absorb, or in a one-shot's turn; `owner_prompt.rb` decides whose words count) | External sources a session keeps fresh ([context.md](context.md)). |
| LLM context strategies | `llm_context_strategy.rb`, `llm_context_view.rb`, `llm_context_stale.rb`, `llm_context_forget.rb`, `llm_context_apply.rb` (`LLMContextApply`), `llm_context_cut.rb` (`LLMContextCut`, chi's own cut), `llm_context_pass.rb` (`LLMContextPass`: the measure and apply before each request, and after a refused one), `llm_context_overflow.rb` (`LLMContextOverflow`: the flag a too long request sets) | What a request sends of the history (none, stale, forget), and when staged trims go in ([internals/llm-context-forget.md](internals/llm-context-forget.md)). |
| Session chains | `session_continue.rb` (`SessionContinue`), `session_chain.rb` (`SessionChain`), `session_chain/links.rb` (`SessionChain::Links`), `session_chain/delete.rb` (`SessionChain::Delete`), `session_chain/delete_preview.rb` (`SessionChain::Delete::Preview`), `continued_from.rb` (`ContinuedFrom`) | A session that continues an earlier one. `SessionChain::Links` is the one chain walker (one listing, or rows given: chi web's schedule marks; `latest`, `first_live`, `root`, `next_of`): `SessionChain.latest`/`.next_of`, `InboxDelivery::Head` and the schedule tick all ask it. `SessionChain.opener_for` gives the text web `continue →` prefills in the new link: the previous link's own first typed message when that link continues one itself, else nil (the 201's `opener`; not saved). `SessionChain::Delete` plans and deletes a link or its chain; `Delete::Preview` supplies the web delete sheet, and `ContinuedFrom` records what a continue must undo ([sessions.md](sessions.md)). |
| MCP server | `mcp_server/protocol.rb` (`McpServer::Protocol`: JSON-RPC in both revisions, no transport, no chi), `mcp_server/tools.rb` (`McpServer::Tools`: `chi_sessions`, `chi_ask`, `chi_wait`, `chi_answer` over a SessionAccess backend through `SessionAccess::Ask` and `Exchange`), `mcp_server/text.rb` (`McpServer::Text`: the results' words), `mcp_server/stdio.rb` (`McpServer::Stdio`), `mcp_server/http.rb` (`McpServer::Http`), `mcp_command.rb` (`chi mcp serve`), `web/mcp_route.rb` (`Web::McpRoute`: `POST /api/mcp`, included through SessionAccessRoutes) | chi as an MCP server ([mcp-server.md](mcp-server.md)); not the `mcp` bundle (chi as a client). Only `tools.rb` names `SessionAccess`: another front builds `Protocol.new(tools: Tools.new(access))`. The caller is a parent agent (`cli:send` / `cli:answer`, `SessionAccess::Ask#agent_line`). |
| chi web's routes | `web/app.rb` (`Web::App`: the gate, `ROUTES`, the shared helpers), `web/request_body.rb` (`Web::RequestBody`: bounded body reads), `web/compression.rb` (`Web::Compression`: gzip for text answers, in `App#call`), `web/message_display.rb` (`Web::MessageDisplay`: saved messages and cards as display items, the owner show's stamped with their turns' drawings and carrying no parts (a step's ✂ marks only), the participant show's with their parts, `POST /api/render`), `web/session_show.rb` (`Web::SessionShow`: `GET /api/sessions/:id` with its `cards`, `tail` and `timing` re-reads, `GET …/output`, the timing payload), `web/session_create.rb` (`Web::SessionCreate`: `POST /api/sessions`, a continue), `web/session_control.rb` (`Web::SessionControl`: answer, command, turn and images, cancel, stop, restart, archive, delete), `web/session_access_routes.rb` (`Web::SessionAccessRoutes`: the session-command routes), `web/ask_routes.rb` (`Web::AskRoutes`: ask, wait tokens, the answer's wait, included through SessionAccessRoutes), `web/ask_create.rb` (`Web::AskCreate`: a create that answers its first turn), `web/ask_follow.rb` (`Web::AskFollow`: an answer with `reply_for` goes on to the turn its message was forwarded to), `web/ask_answer.rb` (`Web::AskAnswer`: an ask of `last` that answers the question just heard), `web/client_socket.rb` (`Web::ClientSocket`: whether a request's client is still connected), `web/spoken_answer.rb` (`Web::SpokenAnswer`: the words for it and for a question, and the choice words name), `web/last_ask.rb` (`Web::LastAsk`: the owner's `last`, the question heard and the last request_ids, `last_ask.json`), `web/verify_fresh_routes.rb` (`Web::VerifyFreshRoutes`: Verify fresh children), `web/working_set_routes.rb` (`Web::WorkingSetRoutes`: the working set routes), `web/edits_routes.rb` (`Web::EditsRoutes`: the edits list and the user's change, [internals/llm-context-edits.md](internals/llm-context-edits.md)), `web/running_routes.rb` (`Web::RunningRoutes`: what a session runs now and a stop for one row, [internals/bridge.md](internals/bridge.md#running-now)), `web/context_routes.rb` (`Web::ContextRoutes`: attached context's list, show, add and delete), `web/viewer.rb` (`Web::Viewer`: page capabilities), `web/push_routes.rb` (`Web::PushRoutes`: `/api/push`, its subscriptions, prefs, test and presence), `web/block_renderer_routes.rb` (`Web::BlockRendererRoutes`: `GET /api/block_renderers` and one renderer's file, [internals/block-renderers.md](internals/block-renderers.md)), `web/reload_check_route.rb` (`Web::ReloadCheckRoute`: `POST /api/sessions/:id/reload_check`, the opt-in `web.reload_check`'s counts from the page's `reload_check.js`, 204 and one `reload_checked` log line, with `reload_mismatch`, its `kinds`, `excused` (ACCEPTED ids) and `explained` when the turn read otherwise after a reload; the worker's version is chi web's own view, its sidecar) | The handlers `App`'s `ROUTES` name, in the file that holds their kind; each mixin is included in `App` and reads its helpers and ivars, so `app.send(:handle_show, …)` and the specs that stub `App` methods work as before. The shared body reader caps incoming requests. |
| Web Push | `web/push.rb` (`Web::Push`: `Runtime`, `preflight!`, the `web.push.*` settings), `web/push/crypto.rb` (`Push::Crypto`: RFC 8291 aes128gcm, RFC 8292 VAPID), `web/push/store.rb` (`Push::Store`, `Store::Sub`: `web-push/vapid.pem`, `subscriptions.json`), `web/push/client.rb` (`Push::Client`, `Client::Result`), `web/push/attention.rb` (`Push::Attention`: notify.js's rules in Ruby, shared cases in `spec/fixtures/attention_cases.json`), `web/push/presence.rb` (`Push::Presence`: the pages' "in front" reports), `web/push/notifier.rb` (`Push::Notifier`, a hub subscriber with a sender thread), `web/push_routes.rb` (`Web::PushRoutes`), `private_files.rb` (`PrivateFiles`, shared with the grants), `public/sw.js`, `public/push.js`, `public/manifest.webmanifest` | chi web pushes what the tab notifies for (approvals, questions, step-limit questions, cards, failed turns; done turns to a device that asks) to the owner's Home Screen app over an https public URL: the Notifier turns the hub's new attentions into show pushes after a hold, unless a chi web page is in front, at most 30 an hour, with one retry and a restart catch-up (`sent.json`) (each carries the keys still open, and the badge; no close push: every push shows a notification); the bell (`notifications.js`) subscribes the device, and the service worker and the page close the answered ones. See [internals/web-push.md](internals/web-push.md). |
| While you were away | `web/away.rb` (`Web::Away`), `web/away/store.rb` (`Away::Store`: `web_away.json`), `web/away/rows.rb` (`Away::Rows`: which sessions, in which group), `web/away/own_line.rb` (`Away::OwnLine`: the owner's last line in a session), `web/away_routes.rb` (`Web::AwayRoutes`) | when the owner was last here, and the one list every device gets when they come back: from the pages' presence reports, the prompt history's time and the hub's sessions. Owner only. See [internals/web-push.md](internals/web-push.md) (While you were away); the page's side is `public/away_wiring.js` and its modules: [internals/web-frontend.md](internals/web-frontend.md) (While you were away). |
| chi web's updates | `web/update_check.rb` (`Web::UpdateCheck`), `web/update_ops.rb` (`Web::UpdateOps`), `web/auto_update.rb` (`Web::AutoUpdate`) | The RubyGems checker and its `update_check.json`; the install, worker-restart and chi-web-restart operations (one at a time) the owner's routes and AutoUpdate share; `update.auto: install`'s thread (install when no turn runs, then idle workers and chi web). See [configuration](configuration.md#unattended-updates-updateauto). |
| Behind an auth proxy | `web/public_url.rb` (`Web::PublicUrl`: `web.public_url`, `web.proxy.identity_header`, `web.proxy.owner`), `web/proxy_gate.rb` (`Web::ProxyGate`, mixed into App; `RawHeaderNames`, prepended to WEBrick's request by `Web::Server`), `web/link_codes.rb` (`Web::LinkCodes`: the links' one-time codes), `proxy_trace.rb` (`ProxyTrace`), `web/public/token_fragment.js`, `web/public/auth_lost.js`, `web/tunnel.rb` + `web/tunnel/tailscale.rb` (`Web::Tunnel`, `Web::Tunnel::Tailscale`: `chi web --tunnel tailscale`, Tailscale Serve set for one run and the PublicUrl it makes) | Experimental: chi web behind an auth proxy. Every request needs the token; a proxied one's owner also needs the identity header (one clean value under one name); the `__Host-` cookie, an absolute `Location` from the public URL, https links with a one-time code in the fragment; the page's lost-sign-in banner. Bridges refuse proxy traces ([configuration.md](configuration.md#behind-an-auth-proxy)). |
| Participants | `participants.rb` (`Participants`, the `participants.json` sidecar), `share_command.rb` (`ShareCommand`, `chi share`), `session_participants.rb`, `participants_watch.rb`, `grants.rb` (`Grants`), `participant_exposure.rb` (`ParticipantExposure`), `participant_prompts.rb` (`ParticipantPrompts`), `participant_name.rb` (`ParticipantName`), `participant_turn_mode.rb` (`ParticipantTurnMode`), `web/principal.rb` (`Web::Principal`), `web/participant_access.rb` (`Web::ParticipantAccess`: the participant's gate and routes), `participant_grants.rb` (`ParticipantGrants`: the owner's list, terms, invite, cap and revoke, which chi web's routes and chi share call), `web/participants_admin.rb` (`Web::ParticipantsAdmin`: the owner's invite, list, revoke and cap routes), `web/participant_review.rb` + `web/participant_view.rb` + `web/non_owner_reads.rb` (`Web::ParticipantReview`, `Web::ParticipantView`: core's allowlist helper used by ParticipantInput and ParticipantDrawings, `Web::NonOwnerReads`: what chi web hands a participant itself), `web/participant_show.rb` (`Web::ParticipantShow`), `web/participant_images.rb` (`Web::ParticipantImages`), `web/participant_history.rb` (`Web::ParticipantHistory`: prompt history), `participant_uploads.rb` (`ParticipantUploads`), `participant_revise.rb` (`ParticipantRevise`), `participant_messages.rb` (`ParticipantMessages`), `revise_anchor.rb` (`ReviseAnchor`), `redact.rb` (`Redact`, `Redact::Viewer`: the redaction every string a participant gets passes, also the Engine's Verify quote check), `participant_input.rb` (`ParticipantInput`: core's input filter), `participant_drawings.rb` (`ParticipantDrawings`), `worker.rb` (`Worker#audiences`: registers loaded declarations through `AudienceRoles`), `audience_roles.rb` (`AudienceRoles`: core's role-specific audience registration), `bridge/audience_pipeline.rb` + `bridge/audience_text_guard.rb` + `bridge/audience_never_list.rb` (an audience's core stages around its projector: `Bridge::AudiencePipeline`, `AudienceTextGuard`, `AudienceNeverList`), `share_terms.rb` (`ShareTerms`: an invite's terms, refused without the participants bundle), `bundles/participants/plugin.rb` + `projector.rb` + `fold.rb` (`Plugin` declares the participant audience; `Projector` and `Fold` provide its presentation), `guardrails/pair_boundary.rb` + `guardrails/participant_refusal.rb` + `guardrails/review_paths.rb` | The people an owner invites into one session through chi web: their grants and gate, what they read, their turns under the owner's guardrails. Their own prompt history, display names and turn-mode decision are kept apart from the owner's paths ([internals/participants.md](internals/participants.md), [guardrails.md](guardrails.md)). |
| Analytics | `analytics_file.rb` (`AnalyticsFile`), `session_metrics/totals.rb` (`SessionMetrics::Totals`), `session_metrics/model_segment.rb` (`SessionMetrics::ModelSegment`) | A session's `analytics.json` (`SessionMetrics#persist`); the sums over its turn records (`Totals`: tokens, cost, speeds, kept as running counters) and their split per model after a `/model` switch (`ModelSegment`: a run of turns on one model, the `model_segments` rows); `session_metrics/cost.rb` (`SessionMetrics::Cost`): the spend `ctx.cost` reads; `session_metrics/usage.rb` (`SessionMetrics::Usage`): the work `ctx.usage` reads. `session_metrics/side_totals.rb` (`SessionMetrics::SideTotals`) and `side_usage.rb` (`SideUsage`): the side requests' sums, apart from the turns'. |
| Images / vision | `image_store.rb` (`ImageStore`), `vision_support.rb`, `vision_context.rb`, `vision_refusal_store.rb` (`VisionRefusalStore`) | Stored prompt images, whether a model takes them, and which models' providers refused them in this worker (until a `/model` to that model). |
| Toolkits | `toolkit.rb` (`Toolkit`), `toolkit_binding.rb` (`ToolkitBinding`, the Engine's seam), `toolkit_command.rb` (`/toolkit`), `tools/registry.rb` (`Registry#toolkit`), `tools/tool_surface.rb` (`ToolSurface#left_out`, read by the prompt and `/toolkit`), `web/public/toolkit_chip.js` | Which registered tools a session's prompts declare: saved in the session, resolved at a turn's start (`Engine#apply_toolkit!`), named in the prompt's not-loaded line, a kit's prompt text after the appended files; `chi.toolkit` and `ctx.use_toolkit` for plugins ([configuration.md](configuration.md#toolkits)). |
| Tool index | `tools/tool_index.rb` (`Tools::ToolIndex`), `tools/deferred_tools.rb` | `find_tools` and `call_tool`: the tools a session knows but doesn't declare one by one (an mcp bundle's servers through `chi.tool_source`, the built-ins its toolkit leaves out), searched and called by name ([plugins.md](plugins.md)). On `api: anthropic` they also go out deferred, a hit loads its matches and the model calls them by name ([internals/anthropic.md](internals/anthropic.md)). |
| Tool output cut | `tool_output_cut.rb` (`ToolOutputCut`), `tool_output_files.rb` (`ToolOutputFiles`) | A tool's output over `max_tool_output_chars` (a `memory_read`'s: `memory.read_max_chars`, 0 = none, plus a guard at half a known window), cut by the tool's policy; an execute's whole output and a web_fetch's whole text saved in the session's `tool_output/` folder ([internals/tool-output-limits.md](internals/tool-output-limits.md)). |
| Steer delivery | `steer.rb` (`Steer`), `speaker.rb` (`Speaker`: who wrote a message, `Speaker.of`, and its predicates and constants; Steer keeps the wire), `delivery.rb` (`Delivery`), `steer_cut.rb` (`SteerCut`), `steer_cut_note.rb` (`SteerCutNote`: the shared `/cut` acknowledgement), `generation_phase.rb`, `waiting_steer.rb`, `steer_cut_after.rb` (`SteerCutAfter`), `cut_policy.rb` (`CutPolicy`) | A message for a running turn: at the next boundary, cutting a thinking-only generation, or queued for the turn's end ([internals/engine.md](internals/engine.md)). |
| Prompt files | `prompt_files.rb` (`PromptFiles`) | The AGENTS.md chain (root → cwd) and the appended files the system prompt carries. |
| Model settings | `effective_model.rb` (`EffectiveModel`, `ModelChoice`), `model_alias_switch.rb` (`ModelAliasSwitch`: alias-switch notices and cache cost), `model_switch_effects.rb` (`ModelSwitchEffects`: what a switch changes in the session's own settings, and its lines), `session_model_name.rb` (`SessionModelName`: alias carry and session names), `model_lookup.rb` (`ModelLookup`: every layer's input), `model_profile.rb` (`ModelProfile`), `model_settings.rb`, `sampling_settings.rb`, `model_catalog.rb` (`ModelCatalog`), `model_notes.rb` (`ModelNotes`) | The effective model's settings as one snapshot per read, a model's prompt format, its `models:` entry, its request parameters, the pickable model rows (`chi models`, `/api/models`), the notes its prompt loads. |
| A create's model lines | `spawn_notice_result.rb` (`SpawnNoticeResult`), `create_notice_result.rb` (`CreateNoticeResult`: `create_notice_result.json`) | Which of a new session's model lines were saved in its conversation and which only its creator can say (`notice_lines`, `model_warning`); the file repeats them to a `request_id` retry of `Web::AskCreate`. |
| Chat requests | `llm/chat_loop.rb` (`LLM::ChatLoop`), `llm/chat_wire.rb` (`LLM::ChatWire`) | The chat hosts' loop, and the conversation as its request's messages ([internals/engine.md](internals/engine.md)). |
| Session settings | `session_setting.rb` (`SessionSetting`), `session_model_settings.rb` (`SessionModelSettings`), `level_setting_command.rb` (`/thinking`, `/reasoning-history`), `llm_context_command.rb`, `toolkit_command.rb`, `thinking_notices.rb` (`ThinkingNotices`), `native_loop_notice.rb` (`NativeLoopNotice`) | A session's own llm_context, thinking, reasoning_history and toolkit: their chips (session state, `/stats`, `:command_ran`, the web), the commands that set them, the thinking level's notices. |
| Dialects | `llm/dialect.rb` (`LLM::Dialect`) | What an `api: anthropic` provider's `/v1/messages` does differently (`dialect: fireworks`) ([internals/anthropic.md](internals/anthropic.md)). |
| Logging | `log.rb` (`Log`), `log_subscriber.rb` (`LogSubscriber`), `log_path.rb` (`LogPath`), `log_line.rb` | The debug log: tagged records, a session's event trail, where the file goes ([configuration.md](configuration.md#debug-log-file)). |
| Stores | `reminder_store.rb` (`ReminderStore`), `recap_store.rb` (`RecapStore`) | A session's reminders, and its idle recap (`recap.json`). |
| Schedules | `schedules.rb` (`Schedules`, its `Entry`, `Tick`; the tick walks chains over one `SessionChain::Links`), `schedule_command.rb` (`ScheduleCommand`) | Durable schedules that outlive every worker: versioned `<state dir>/schedules.json` and its `schedules.lock`; rewrites preserve unknown keys and entries missing required members. The tick's busy check (a live worker asked over the Bridge's `GET /activity`, the files when there is none), the chain prune. `chi schedule` is this machine only. See [Scheduling](scheduling.md). |
| Reply waits | `reply_wait.rb` (`ReplyWait`, `GONE_AFTER`: the one dead-worker rule), `reply_wait/poll.rb` (`ReplyWait::Poll`, one look per poll), `reply_wait/target.rb` (`ReplyWait::Target`: which turn a wait binds, cursor, baseline, `owner_grace`; `first_message`, `message`, `wait_only`, `answer`, `participant`, `from_cursor`), `reply_wait/liveness.rb` (`ReplyWait::Liveness`: one owner and link read per look; `#owner?` and `#starting?` for gone, `#worker_owned?` for an open question) | `chi send --wait`, `chi answer`, a participant's wait, the delegate tools and delegate reports wait through `ReplyWait.call(id, **target.to_h, …)` ([sub-agent.md](sub-agent.md)). |
| Session rows | `session_row.rb` (`SessionRow`) | A session as the lists see it: scalar facts only, built by `SessionManager.session_rows` (one owner, link, recap and analytics read each), `#to_summary_h` the summaries route's body and `.from_summary_h` a remote's rows read back, `#cli_line` the one `chi sessions list` line, `.running_or_starting?` the delegates' and Verify fresh's "running" (a 15 s grace for a worker on its way). A leaf: never session_manager or web. |
| Setup and update | `bootstrap_command.rb`, `bootstrap/`, `update_command.rb`, `update_lock.rb`, `gem_update.rb` | `chi bootstrap` (first config.yml, system bundle, core profile) and `chi update` (the gem, shipped bundles, the macOS helper). |
| Process groups | `process_group.rb` (`ProcessGroup`) | A command in a process group of its own, stopped as a group (TERM, grace, KILL): execute, tasks, context fetches, the mcp bundle's servers. |
| Desktop | `helper_launch.rb` (`HelperLaunch`), `desktop_command.rb`, `update_command/helper_refresh.rb`, `bundles/desktop/scripts/` | `chi desktop`, the macOS "Send to chi" helper ([desktop.md](desktop.md)). `HelperLaunch` reads the installed app's launch file (does it still start chi, boot the chi home, read this config, is the app behind its sources) for `chi home doctor`, the first-start hint and the first chi home; the rest is the desktop bundle, reached through `chi bundle run desktop` only (`DesktopCommand` forwards to it, `UpdateCommand::HelperRefresh` runs its `refresh` as a child for `chi update`'s row): `ChiDesktop::MacOS` builds the app and writes the file from `runtime.chi`; `ChiDesktop::Refresh` does only what its state needs. The helper's Swift side: the panel (`Panel.swift`), the chi CLI runner (`ChiRunner.swift`), the session rows and the chi calls a send makes (`Sessions.swift`: `SendPlan`; `ChiHelper --sessions` and `--send-plan` are their CLI seams), agent terminals behind `AgentTerminal` (`AgentTerminal.swift`, `Kitty.swift`, `Tmux.swift`; `ChiHelper --agents` is their CLI seam). |
