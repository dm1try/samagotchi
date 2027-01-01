# CLI and terminal

## Commands

- `chi bootstrap [HOST[:PORT]|URL]` — first setup: find the model server (llama.cpp, OpenAI-compatible or Anthropic Messages), pick the model, send a test request and write config.yml, or add a `hosts:` entry to an existing one (see [First setup](#first-setup))
- `chi` — start a session in a background worker and attach the terminal to it, so the Web UI (or another terminal) can share it (see [Sharing a session](#sharing-a-session))
- `chi -p "your prompt"` — run a prompt, then stay attached
- `chi -p "your prompt" --non-interactive` — run a prompt, print the answer, exit
- `chi --resume <session-id>` — resume a prior session (in its worker)
- `chi scratch [options]` — a one-time session in this folder, attached like plain `chi`, that leaves nothing behind (see [Scratch sessions](#scratch-sessions))
- `chi --attach <session-id>` — attach the terminal to a session's worker (e.g. one started from the Web UI), waking one if it has exited
- A session id can be shortened to any unique prefix (like git): `chi --attach 2ea8`. `--resume`, `--attach`, `sessions stop`, `sessions archive` and `sessions delete` take one; an ambiguous prefix lists the sessions it matches.
- `chi web [--port 4567] [--open] [--scope=all] [--start-dir DIR]` — start the Web UI (single localhost port session control plane) on this project's sessions (a git repository or a `chi project init` folder; `--scope=all`, or a folder in neither: `/?scope=all`, every session); if a chi web already runs on the port, print (with `--open`, open) its page for this folder and exit. Something else on the port (an older chi web too) exits 1 with "port N is in use"
- `chi web --web-host lan` — the Web UI on your home network too, for your phone: a link with an access token and its QR code (see [chi web on your phone](#chi-web-on-your-phone)); `chi web --new-token` replaces chi web's access token (the LAN link, `--tunnel tailscale` and a proxy use it too), so old links, QR codes and cookies stop working; participant grants are unaffected
- `chi web --start-dir DIR` (config `web.start_dir`) — the folder chi web starts in, in place of the one you run it in (`~` and a relative path work; chi web never changes its own folder): its page opens on that folder's project (the printed link, a bare `/`, the LAN link and its QR code, the Home Screen app), and a new session from the all view starts there; the header's project chip switches projects, and its picker has a `New project…` row for creating a project folder (a path inside a git repository opens that repository's project and the folder is left as it is, nothing marked). One that isn't a folder exits 1; `--start-dir` without `web` exits 2. A chi web already running in another folder keeps it (the second one says so: restart it to change it)
- `chi web --tunnel tailscale` — the Web UI over https on your tailnet, for your phone anywhere: Tailscale Serve (never Funnel) on this machine's `<machine>.<tailnet>.ts.net` name for this run, the owner your Tailscale login, turned off on exit (see [Tailscale Serve](configuration.md#tailscale-serve-your-tailnet)); `--tunnel` without `web` exits 2
- `chi web push ls [--format json]`, `chi web push rm ID`, `chi web push test [ID]` — the phones chi web pushes to (see [Phone notifications](configuration.md#phone-notifications-web-push)): list them (short id, label, origin, added, last delivery, done turns, last error; `stale` for one made on another public URL than chi web's now: never sent to), remove one, or send a test notification to ID or to every device not stale. chi web need not run; nothing printed holds a device's push address or keys. A usage error exits 2; a store others can read, a corrupt one, an unknown device or a failed test push exit 1. This machine only: `chi --remote X web push` exits 2
- `chi web --web-markdown` / `--no-web-markdown` — opt in to, or opt out of, sanitized Markdown rendering for completed assistant messages, the stage's asking text and a resolved question card's reply (`web.markdown`, off by default; `--no-web-markdown` turns a config's `web.markdown: true` off for this run)
- `chi web --no-web-working-set` — turns the stage view's working set off (on by default; `--web-working-set` turns a config's `web.working_set: false` back on): what each turn brought into the model's context, in the stage and under each finished turn; `?working_set=1|0` on the page URL overrides it (see [The working set](#the-working-set))
- `chi web --web-stage-collapsed` / `--no-web-stage-collapsed` — every session's stage starts folded to its status row, or not (`web.stage_collapsed`, off by default); a session folded or unfolded by hand keeps its own fold in that browser
- `chi sessions list|stop|restart|archive|unarchive|delete|prune|clean|stats|migrate` — manage persisted sessions; `list` shows this git project's, `list --scope=all` every one, a delegated session with `↳ <parent>`, `list --archived` the archived ones too (see [Sessions](sessions.md)); one line per session (`<id>  <state>  <ctx>  <updated_at>  <text> [flags]  ↳ …  ↪ …`) and one footer (`N session(s) (sort=… order=…)`, or the project note) for the plain list, the `--live`/`--cwd` text and `--remote` (a broken session's state is `damaged: <why>`: its messages file can't be read, [Messages file](sessions.md#messages-file)). `stats ID` prints a session's cost, tokens and progress, and its own settings (`--set`; a `settings:` line), from a live worker's `GET stats`, else its saved `analytics.json` (`--format json` one object, with `settings`), without running a model turn. `migrate` moves saved sessions to the current storage format (see below). A usage error (an unknown subcommand or flag, a flag missing its value, `stop`, `restart` or `delete` with no ids, `unarchive --stop-tasks`, a bad `list --format`, `--scope`, `--sort` or `--order`, a `--days`, `--keep` or `--limit` that isn't a whole number) exits 2; an unknown or refused session exits 1
- `chi note [--source NAME] [-m TEXT] (ID|PREFIX)... | --all` — add a context note (TEXT or stdin) to sessions: background the model sees on its next turn; it starts no turn (see [Sessions: Context notes](sessions.md#context-notes))
- `chi broadcast [-m TEXT] [--all] [--dry-run]`, `chi broadcast log [--last N] [--format json]`, `chi broadcast deliver BROADCAST_ID (ID|PREFIX)...` — share one piece of information (TEXT or stdin) with every session it may concern, as a context note from `broadcast` (see [Broadcast](broadcast.md))
- `chi context <add|push|ls|show|refresh|rm|mute|unmute> …` — attach live external text to sessions (a command chi runs every so often, or text pushed in); the model gets a short note when it changes and reads it with `context_read`; `chi context add <URL>` attaches a GitHub PR with the github-pr bundle; `chi context push NAME -m TEXT` (the long form is `--message TEXT`) gives a `--push` source its new text, read from stdin when no `-m` is given (see [Attached context](context.md))
- `chi peer pair|unpair|say|ls …` — a peer agent's side of a session (a Claude Code or Codex session paired with it; see [Peers](peers.md)): `pair NAME ID [--address ADDR] [--from TEXT] [--peer-session ID]` pairs (a continued session's chain's live link, named; refused for a live worker older than the mailbox: restart it; `--peer-session`: the peer's own session id, which a resume refreshes by), `pair NAME --here --address ADDR …` pairs with no id (the session that waits for NAME in this folder's project, else the project's live session paired with this peer already, by its peer session or this address (said paired, nothing written), else the project's one live session, else exit 1 with the candidates; a session paired with another peer already, or one another pairing is taking now, exits 1 too: `--here` never replaces a pairing; this machine only), `announce NAME` is a peer's start hook: `announce claude` Claude Code's (lists this Claude here from the hook's stdin and `CLAUDE_*` env, refreshes its pairings, takes a waiting session), `announce codex` Codex's (from the hook's stdin alone: a fresh interactive Codex, read from its rollout's first line, takes the waiting session; a `codex exec`, a resume or a subagent never does); it prints only lines for the peer's start context, exit 0 always; this machine only, `unpair NAME ID` ends the pairing (its messages stay), `say NAME ID (--wake|--nowake) [--summary TEXT] [--re REF] [-m TEXT] [--wait SECONDS]` leaves a message and prints what chi did with it (`#12 received · woke chi`, `held: … · waits for the user's next message`, `noted`, or why it can't say yet), `ls ID [--format json]` the session's peers, their messages and receipts. A refusal exits 1 (nothing written), a usage error 2; `--remote` runs it through that machine's chi web, which waits for the say
- `chi peer mail NAME` — a local peer hook: reads its JSON on stdin, offers waiting messages and confirms hand-over; silent on failure, never starts a worker.
- `chi context report [--days N]` — the candidate judge's counts from `context_candidates.jsonl`: candidates proposed, mentioned, attached or declined by you; the judge's asks; what it would attach per threshold, and how that agrees with what you did (this machine only; see [The log and the report](context.md#the-log-and-the-report))
- `chi send [-m TEXT] [--image PATH]... [--cut | --queue] [--as NAME] (ID|PREFIX)...` — send a message to sessions as if typed there (from an agent, as that agent: `--as NAME` or its marker, see [An agent's messages](sub-agent.md#an-agents-messages-driver-and-visitor); `--new --driver NAME` names a new session's driver): a turn starts (or a running one takes it at its next step; `--cut` asks it to cut long thinking for it; `--queue` runs it as a turn of its own after the running one, and `--queue --wait` waits for that turn's own answer); piped stdin goes above `-m` as quoted context, and `--image` attaches images (see [Sessions: Sending a message](sessions.md#sending-a-message)); to a session that was continued it goes to its chain's newest link (`3f9a1c2e → 7b2d41aa (continued)  sent`; the old link stays archived; one being continued right now waits up to 10 s for its new link, then `refused: session 3f9a1c2e is being continued as 7b2d41aa-…; send again in a moment`), so a chain's first id is a stable address; `--new` starts a session with it instead (`--new --continues ID|last:ID` the next link of that session's chain, see [Session chains](sessions.md#session-chains)), and `--wait` prints the answer (`--wait ID` with no message waits for the next reply without sending — to an idle session whose last turn already ended, that ended turn's reply or end comes back; `--wait --turn T ID` with no message waits for exactly turn T, whether running, queued or last ended; `--format json` includes its `turn_id` when known, for waiting again after exit 3 or 4; exit 3 a question waits, its options on stderr; exit 4 `--timeout` passed with the turn still running; see [Starting a session](sessions.md#starting-a-session))
- `chi answer ID --question QID (--option N|LABEL)... [--text T] [--timeout S] [--format json]` (or `--dismiss`) — answer the question a session waits on (the one `chi send --wait` exited 3 with), then wait and print what comes next as `chi send --wait` does: the reply (0), the next question (3), still running after `--timeout` (4). `--option` is 1-based or the label, repeated on a multi-select question; `--text` is free text, or a Deny's reason; `--dismiss` leaves it unanswered and the model finishes its reply. A question no longer open (the web answered first) isn't answered again: it waits for that turn's reply. An option the question doesn't offer exits 2; a worker that is gone exits 1 (`send the task again: chi send --wait -m "…" ID`). What a parent may pick follows `guardrails.parent_answers`, or the session's own `parent_answers` when stricter (`soft`, the default: a deny, a plain answer, Continue and "Allow once"; `standard`: no allow; `hard`: no Continue either), never a wider scope or an allow on chi's own config; a refused pick exits 1 with what to answer instead (a convention, not a security boundary; see [Guardrails](guardrails.md#answers-from-a-parent-agent))
- `chi schedule <add|edit|list|show|tick|run-now|enable|disable|cancel>` — durable schedules on this machine: a prompt with a clock that fires out of no worker (cron, systemd, or chi web's hub with `schedule.auto_tick`), as the next link of a session's chain or as a turn in the session itself (see [Scheduling](scheduling.md) and [Durable schedules](#durable-schedules-chi-schedule)). A usage error exits 2, an unknown session or schedule 1; `chi --remote X schedule list` exits 2
- `chi remote add NAME URL [--token-file F | --token-stdin]`, `chi remote ls`, `chi remote rm NAME` — the other machines whose chi web the session commands reach with `--remote NAME` (see [Remote sessions](#remote-sessions))
- `chi share ID --name NAME [--identity EMAIL] [--expires 3d] [--cap 2]`, `chi share ls [ID]`, `chi share cap ID P DOLLARS`, `chi share revoke ID [P] | --all` — invite a participant into a session through chi web on the LAN, whose turns act under your guardrails (a link of their own, 7 days, a $2 spending cap; needs the participants bundle), list them, change one's cap, revoke them (see [Participants](#participants))
- `chi mcp serve` — chi as an MCP server on stdio: an MCP host (Claude Code, Codex) drives the sessions with four tools (`chi_sessions`, `chi_ask`, `chi_wait`, `chi_answer`); `claude mcp add chi -- chi mcp serve`. chi web serves the same at `POST /api/mcp` (see [chi as an MCP server](mcp-server.md))
- `chi --remote NAME send|answer|note|context|peer|sessions|share|mcp …` (or `CHI_REMOTE=NAME`) — those commands on that machine's sessions, through its chi web (see [Remote sessions](#remote-sessions))
- `chi --remote NAME --attach ID` (`--resume ID`, `--dir DIR [-p TEXT]`) — the attached TUI on a session of that machine (see [Remote sessions](#remote-sessions))
- `chi memory ls [--scope project|system] [--format text|json]` — the memories of both scopes (this folder's project first), one row each: scope, name, size, date, `from <bundle>`, the index description and its model overlays; `chi memory rm NAME [--scope project|system]` removes one as `memory_write` with `remove: true` does: its file and model overlays go to the bundle trash (the line names the dir; `chi bundle trash` lists and empties it) and its index line is dropped. NAME in both scopes without `--scope` exits 2 naming both; a missing NAME or a bundle's memory (`chi bundle uninstall` removes it) exits 1. `chi memory usage [--scope project|system] [--top N] [--format text|json]` reports what the memories cost over the saved sessions: each scope's index tokens and how many of its lines name a memory nobody read, the memories read most by tokens, and the user's own memories no saved session read (`--top` caps the rows per section, 10; no sessions says so and exits 0) — see [Memory: What the memories cost](memory.md#what-the-memories-cost)
- `chi desktop install|upgrade|refresh|uninstall|status` — the macOS "Send to chi" helper: a Service and a ⌃⌥⌘N hotkey that send text or images to a session (live, stopped or new) as a message (⏎, a turn runs) or a context note (⌘⏎). It is the [desktop bundle](bundles.md#the-desktop-bundle)'s command, short for `chi bundle run desktop …` (see [Desktop helper](desktop.md))
- `chi models [--format text|json] [--timeout S] [TEXT]` — list the models every configured host offers, as the names `--model` takes (see [Listing the models](#listing-the-models))
- `chi self` — print version, source dir (checkout or installed gem), config/memory/session paths, model/host and bundles. Run by a session's `execute`, the `model` row (and host, loop, profile, thinking, served model) is **that session's** model, labelled `(this session <id8>; default …)`; elsewhere it is the default, `(default)`. `model key` is the memory overlay key (`<name>.<key>.md`), and `big memories` the memories over `memory.entry_warn_tokens` ([Memory](memory.md#a-memorys-size)), and `model notes` the model notes a prompt of that model loads (`model_notes_deepseek (system, 612 chars)`, `none`; inside a session its `--mute` list is left out). `chi self --model` prints only the model a new session starts on, an alias resolved to its target (the desktop helper's hint). `chi self plugins [NAME]`, run by a session's `execute`, asks that session's worker what runs in its plugins: per plugin the hash, where it came from (`a trial from /path`, `the version this worker started on`), the hash on disk when it differs, a failed mark, and `can reload: yes (the user types /reload NAME; the agent asks with plugin_reload; --back loads …)` or `no, …` with the reason `/reload NAME` refuses with, and the agent's approved switch that waits for its turn's end (`probe: 9f3e21aa waits for the turn's end (the agent asked; the user approved)`); `NAME` adds the versions the worker kept (as `/reload NAME --list`) and what the plugin registered at its load, by name (`commands: /knowledge`, `tools: knowledge_search, knowledge_read`, `hooks: before_turn`; the first 40 of a kind, then `…and N more`; under `registered at load:` for a plugin with init tasks, which may add more later). Outside a session, in a one-turn run, with a worker older than this chi (`ask the user to restart the session (or to type /reload there for the list)`) or one that doesn't answer, it prints the plugins on disk and one line saying which. In a session whose worker answers, plain `chi self` adds a `plugins` row when a plugin runs another version than the one on disk or failed (`plugins  4 loaded in this worker, 1 trial, 1 marked failed (chi self plugins lists them)`)
- `chi update [--dry-run] [--to VERSION] [--json] [--no-gem] [--no-bundles] [--no-desktop]` — update an installed chi: the gem, the system bundle, the shipped bundles you installed and the desktop helper, and check the bundles from elsewhere, in one table (see [Updating](#updating))
- `chi home`, `chi home set [--ruby PATH]`, `chi home doctor` — the chi home: the one Ruby (and its gem path) every chi launch boots, whoever launches it. `chi home` shows it (its Ruby, the newest chi in it, gem home and path, `mise`, when and by which chi it was set, and the chi you ran when that is another one; exit 1 with the problem when it can't boot chi), `set` records this chi's Ruby and gem path (or `--ruby PATH`'s own; it must have samagotchi), `doctor` checks it and what should follow it, one row each with `ok`, `warn` or `fail` and what to run (exit 1 on a `fail`; see [Checking it](configuration.md#checking-it-chi-home-doctor)). At a terminal, a chi on another Ruby than the home's says so in one dim line a day. This machine only (see [The chi home](configuration.md#the-chi-home))
- `chi project`, `chi project init [--new-id | --merge-subfolders] [DIR]` — this folder's project, and making a folder in no git repository one. `chi project` prints how its project was found (`kind` `git`, `marker` or `none`), its `root`, its `top` (where the AGENTS.md chain starts), a marked project's `id` (what its memories and project context are keyed on; else the root's path is) and its project `memories` folder, with a `note` for a marker a repository makes ignored, or a `$HOME` that is a git repository. `init` writes `DIR/.chi/project.yml` with a new `id:` (DIR defaults to this folder and is created when missing), so DIR and every subfolder share one memories folder (kept when DIR moves or is renamed), group their sessions and take `chi context --project`; it writes nothing in a git repository (the repository already is the project, exit 0), says so (with the id) for a folder already marked, refuses `$HOME`, a folder above it and `/` (exit 1), and marks a folder inside another marked project as its own, nested one. On a folder marked without an id (an older chi's marker) it adopts one: the folders keyed by its path move to the id, each leaving a link by its old name, and it says what moved and names memories an earlier path left (refused, exit 1, while a session of the project runs). `--new-id` gives a marked folder a fresh id with a copy of its memories and project context (a copied folder going its own way; refused elsewhere, exit 1). Memories a session on this machine saved in a subfolder before init (keyed by that subfolder's path) are named by `init` and by `chi project` (a `note`); `--merge-subfolders` moves them into the project's memories folder (marking DIR first when it isn't yet): a memory the project has by that name, or a bundle's, stays and is named, an emptied folder is removed; refused, exit 1, while a session in DIR runs; not with `--new-id` (exit 2). It prints the root, the id and the memories folder (with the memories already there: a folder chi ran in at its top keeps them, moved to the id), the running sessions in DIR to restart (`chi sessions restart ID`: their prompt keeps the old project) and, when DIR has saved sessions, that a running chi web groups them after its restart. This machine only. See [Projects without git](memory.md#projects-without-git)
- `chi bundle install|upgrade|uninstall|status|diff|list|run|build|trash|new|test|check` — manage memory bundles (see [Plugins](plugins.md) and [Bundle hooks](hooks.md#bundle-hooks)); `list` shows the installed ones and the ones shipped with chi, which `install <name>` installs; `upgrade <name>` upgrades an installed bundle by name from the source it came from (its folder, archive or git URL), `upgrade <source>` from a new one; `core` and `dev` are profiles that install a set of them (see [Bundle profiles](memory.md#bundle-profiles-core-and-dev),  [Guardrails](guardrails.md), [Bundles](bundles.md#the-btw-bundle), [the mcp bundle](bundles.md#the-mcp-bundle) [the loop-guard bundle](bundles.md#the-loop-guard-bundle), [the check-in bundle](bundles.md#the-check-in-bundle) and [the skills bundle](bundles.md#the-skills-bundle)). `trash` lists and empties the bundle trash (moved files from uninstalls/upgrades). `install`/`upgrade` `--force` overwrites existing entries and also installs a bundle whose `requires_chi` this chi doesn't meet and a memory, plugin or script whose bytes disagree with its manifest `sha256`; without it such a bundle or file is refused (exit 1), nothing written. `install` and `upgrade` (`--dry-run` too) start with the bundle and its version: `NAME OLD → NEW` when it changes, `NAME VERSION` when it doesn't (or for a new install), and `NAME VERSION (already current)` when the run writes nothing, in place of the `Up to date: …` line. A plain `install` of a bundle that is already installed from the same source rewrites its rules, plugin, scripts and record: the summary lists a file that already holds the bundle's bytes as `Up to date: …`, one you wrote as `Skipped: …`, and ends with `NAME was already installed from SOURCE: its rules, plugin and scripts now match it and its record was rewritten` (plus, when a memory was kept, `your own copies of its memories were kept (chi bundle upgrade NAME merges the bundle's changes into them)`). A source with class-file hooks (`hooks/*.rb` or a manifest `hooks:` entry) is refused, `--dry-run` too; an older install's hooks are removed by the next install or upgrade (`Removed (chi no longer loads class-file bundle hooks): …`, an edited one copied to the trash first; see [Class-file hooks are retired](hooks.md#class-file-hooks-are-retired)). `status NAME` lists the bundle's guardrail rules and scripts beside its plugin, each `[ok]`, `[missing]` or `[modified]` (edited: the next install replaces it, its copy kept in the trash; an edited rule doesn't load, so it counts in `issues=`), and `diff NAME` names an edited rule or script with its recorded and current sha256 (chi keeps no base text for them). `-h` or `--help` after a subcommand prints that subcommand's help (after `test`'s `--` it goes to the test runner; the bare word `help` is a name or source). A usage error (an unknown subcommand or flag, a missing argument, a bad `build --scope`) exits 2, as for the other subcommands. Plain `chi` and `chi web` exit 1 on an unknown flag, a flag missing its value or a stray argument. `new`, `test` and `check` are for writing one: see [Writing a bundle](#writing-a-bundle-new-test-check)

- `chi page run NAME [name=value …] [--format text|json|lines]` — run the page script `~/.config/samagotchi/pages/NAME.rb` (else an installed bundle's page NAME: [Pages from a bundle](pages.md#pages-from-a-bundle)) in a Ruby process of its own (in the pages folder, cut at 30 s with what it started) and store what it built; it prints a summary per block (a text's first lines, a table's labels, first rows and total, a walk's steps), or `error: line N: …` with the script's stderr and "the result of … is kept". A `name=value` sets a param the script declares with `param` ([Parameters](pages.md#parameters-choices-on-the-page); the run is strict, so a value the page doesn't offer fails it), and the summary prints the stored ones (`params: days=30 (7, 14, 30)`). `--format json` prints the stored page, `--format lines` the stored page in full as lines (`== block N: TYPE` before each block, one line per text line, table row and walk step, `|` between cells; see [Running](pages.md#running)). `chi page list [--format text|json]` — each page's title and `ran … ago`, `failed … ago (line N)` or `(never ran)`, `changed` when the script changed since, and the bundle a page comes with (`--format json`: `bundle`, and `script`, the path of the script it runs). `chi page rm NAME` removes the script and its result; a bundle's page is refused, exit 1 ("page NAME comes with the X bundle: uninstall the bundle or write your own …/NAME.rb"). Exit 1 when the script raised, was stopped or broke a limit, when there is no such page or it is already running; 2 for the command line (an unknown flag, a name that isn't lowercase letters, digits and hyphens, a `name=value` that isn't) — see [Pages](pages.md)
- `chi page show NAME [N] [--format text|json|lines]` — print a page's stored result and run nothing: its title, when it ran, a failure since, each param with its choices (the one shown in brackets), a line per block, and the `chi page run` line for these choices. With a block number N, that block in full; `--format json` and `lines` print the whole page as `run` does and take no N. Exit 0 for a page that never ran or whose last run failed too, 1 when there is no such page or block, 2 for the command line (see [Running](pages.md#running))
- `chi page expect NAME [--why TEXT]` — only inside a chi session, for that session: when the user presses another choice on the page in chi web, the session gets one note with the choices right before the user's next message. For 24 hours; again on the same page starts from the choices shown now. `--stop` ends it. Exit 1 outside a session, for no such page, a page that never ran or one without choices, and `--stop` with nothing to stop; 2 for the command line (see [chi expects a choice](pages.md#chi-expects-a-choice))
- `chi guardrails replay [--dry-run] [--threshold T] [--model M]` — seed System 1's record from the approvals this machine's sessions already answered: each ask is judged by the configured model and written to `guardrails/judgments.jsonl` with the answer the user gave, then a per-rule table prints (asks, allowed, denied, would-be auto-allows, false allows, asks with no judgment). A parent agent's answer is not the user's: only its deny is replayed, and only where the parent could have allowed. `--dry-run` judges without writing, `--threshold` overrides `guardrails.system_one.threshold` for the table, `--model` the configured model for this run (each model has its own record, and judges an ask once). Exit 1 when the model to ask can't be named (`served` with nothing listed), 2 when `guardrails.system_one.mode` is off or no `host` is set; a usage error exits 2 (see [System 1](guardrails.md#system-1-experimental))
- `chi guardrails rule <id>` — print exactly `asks` when that rule is loaded, not disabled and votes `ask` in this `guardrails.mode` for every model; any other line says why not (no such rule, disabled, another mode, it denies, for some models only, rules that failed to load, a config.yml that doesn't parse, `guardrails.enabled: false`). Exit 0 either way, 2 for a usage error. It reads config.yml and the installed bundles as a worker does (`GuardrailWiring#rules`) and takes the rule's id, never a command; the [coordinator skill](bundles.md#the-coordinator-bundle) reads it before it merges without asking
- `chi judgments ls` / `chi judgments report NAME [--days N]` — what [System 1's saved runs](system-one.md) hold: each judgment's digests, runs, labels, failures, models and size; one judgment's counts, p histogram and labels by value. Reads only; local only; `--days` must be a positive whole number.
- `chi toolkit report [--days N]` — grade toolkit suggestions: the kit on mode would have run (the suggested kit when it would have applied it, else the default; an on-mode line's `did` says what it ran) against the tools the session called from that turn on (only that turn when the toolkit was chosen since), `call_tool` targets included, for both the chat and the raw-prompt loop. Each is *covers*, *short of a tool* (naming the tools; a built-in or plugin tool the kit left reachable but didn't declare counts), *wider than needed* (a narrower kit offered in the same ask would also have covered) or *ungradable* (calls it can't read back); then a per-kit tally with what on mode would have done. Includes archived sessions and caps the report at 14 days and 500 sessions. Reads `toolkit_suggestions.jsonl` (each ask logs every offered kit's rules, expanded against the called tools here); it never runs the model or changes a session. Local only; `--days` must be a positive whole number.

- `chi bundle try PATH -p TEXT [options]` — install a bundle in a temporary, filtered sandbox, run one real model turn,
  and print its trace (see [Trying a bundle](#trying-a-bundle)).

### First setup

`chi bootstrap TARGET` names the model server and writes the config for it:

```sh
chi bootstrap 192.168.1.29:8081          # host:port (an IP or localhost: port 8080 when none; a domain: https 443, then http 80)
chi bootstrap https://openrouter.ai/api/v1 --key-env OPENROUTER_API_KEY
chi bootstrap https://api.anthropic.com --key-env ANTHROPIC_API_KEY
chi bootstrap                            # try localhost 8080, 11434, 1234, 8000
```

- **What it is.** llama.cpp (its `/props` answers) and every other server with
  a `GET /v1/models` are OpenAI-compatible servers (`api: openai`; a llama.cpp
  behind https or a public name also gets
  [`control_tokens: escape`](configuration.md#control-tokens-in-text-control_tokens)).
  Only when that list is refused with 400, 401 or 403
  does chi ask Anthropic's way (`anthropic-version`, the key in `x-api-key`,
  once more as Bearer after a 401/403): a list there means Anthropic's
  Messages API (`api: anthropic`, the url without `/v1`; `auth: bearer` when
  only Bearer worked). A server that serves both, such as Splash, stays
  `api: openai`. Fireworks (its host, or model ids under `accounts/fireworks/`)
  on the Messages API gets `dialect: fireworks`; direct Fireworks is found as
  OpenAI-compatible first and stays `api: openai`, with a line saying
  `--api anthropic` takes its Messages API instead. `--api openai|anthropic`
  and `--dialect standard|fireworks` (which implies `--api anthropic`) skip the
  detection. A URL with a path is the API base as given
  (`…/api/v1`); a domain without a scheme is tried over https, then http.
  Each request is tried once, with 5 s timeouts, so a refused port answers
  at once.
- **The key.** A server that answers 401/403 wants an API key: `--key-env VAR`
  names the environment variable holding it (on a terminal chi asks for the
  name); on macOS a key only the login Keychain holds under that name counts
  (docs/configuration.md, "API keys from the Keychain"). Only the variable's
  name is written, never the key.
- **The model.** One model is taken; with several, `--model ID` picks one
  (a terminal gets a numbered list, a script the ids and exit 2). A llama.cpp
  server also shows its context size.
- **The test.** One short chat request ("test: answered in 1.1 s"; `POST /v1/messages`
  on `api: anthropic`); `--no-test` skips it. A failed test still writes the config,
  says so and exits 1. A llama.cpp's test declares a tool: one that refuses it needs
  `--jinja` (or a newer build), and the line says so. A server found as OpenAI-compatible whose `/chat/completions`
  answers 404 gets the hint `try --api anthropic` (a gateway's Messages url that also
  lists the OpenAI way).
- **The file.** With no config.yml it writes a small commented one:
  `default.model` as `<host>:<model>` and one `hosts:` entry named `local`
  (localhost), `lan` (an IP) or after the domain (`openrouter`); `--name`
  sets it. When that name is taken (or a model id starts with it), chi picks
  `name-2` and says why, with `--name` to choose another. An existing file is
  left as it is apart from the new entry, added
  at the end of its `hosts:` block (it gets a `hosts:` block, with a
  `default` entry for its `server:` first, when it has none), after a backup
  to `config.yml.bak-<time>`. `default.model` is set only when the file has
  none. A server already in the file writes nothing (a llama.cpp entry without `api:`
  counts, and stays as it is); a file in YAML flow style
  or with anchors gets the lines printed to paste instead. `--dry-run` shows
  what it would write.
- **The bundles.** Unless writing the config failed, it installs the system
  bundle and the `core` profile (loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap), one line
  each; on a terminal it then asks `Also install dev (known-names, mcp, btw,
  skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes)? [y/N]`. Run again, it installs nothing new: a bundle
  you uninstalled stays out ([Bundle profiles](memory.md#bundle-profiles-core-and-dev)).
  A bundle that fails to install makes the exit 1. `--dry-run` says what it
  would install.
- **Markdown in chi web.** Then, on a terminal and unless config.yml has
  `web: markdown: true` already, it asks `Render answers as Markdown in chi web? [Y/n]`
  (a closed stdin is no). Yes installs the `commonmarker` gem when it is
  missing (`gem install commonmarker` through the Ruby chi runs on; it can take
  a while on a Ruby with no ready-made build yet: compiling it needs Rust, `cargo`,
  and without one the build downloads a temporary copy) and writes `web: markdown: true`
  into config.yml, its comments kept ("web: markdown on (config.yml)"). A failed
  install says so in one line with gem's own error (when the build failed: install
  Rust, or go on without Markdown), writes nothing and
  leaves the exit code as it was. Without a terminal it doesn't ask; a new
  config's next steps then name `chi web --web-markdown`. `--dry-run` says it
  would ask.

### Writing a bundle: new, test, check

The loop for a bundle you're writing (the whole path: [bundle-authoring.md](bundle-authoring.md)):

- `chi bundle new NAME [--dir DIR]` writes `DIR/NAME/` (default `./NAME`; refused when it exists; `NAME` is
  `a-z` first, then `a-z`, `0-9`, `-`, `_`, as a slash command): `manifest.yml` (a block-form `plugin:` entry with
  its sha filled, `requires_chi: ">= <this chi>"`), `plugin.rb` (a `/NAME` command and an `after_tool_call` hook),
  `test/NAME_test.rb` (Minitest on the bundle test kit, passing as written) and `README.md`, then prints the next
  steps. Exit 1 when it refuses, 2 for usage.
- `chi bundle test [PATH] [-- ARGS]` runs the bundle's tests on the Ruby and the lib chi runs on, outside any
  Bundler env: `test/**/*_test.rb` on Minitest (`-r samagotchi/testing/minitest`), or else `spec/` on RSpec with
  the kit (`--options /dev/null -r samagotchi/testing/rspec`, as `rake bundles:specs`). `ARGS` go to the runner
  (`-- -n /name/`). Exit status: the tests'; 1 with no tests; 2 for usage, or when minitest / rspec doesn't load on
  chi's Ruby (minitest is one of chi's gems; rspec is optional). The tests run the bundle's code as written, with
  your environment (the kit sandboxes each test's HOME and XDG dirs, not the process).
- `chi bundle install --dev PATH` installs the bundle in the local directory `PATH` (not a git URL, archive or name:
  exit 2) as a link to it: its plugin, rules, scripts and `manifest.yml` are `PATH`'s own files, so an edit applies at the
  next worker or `chi web` restart with no re-install (a manifest edit to `block_renderers:` shows in chi web's next
  request; a new `scripts:` or `plugin:` entry needs `chi bundle install --dev PATH` again, since the record
  has no entry for it), and no sha256 is checked for any of its files, including its memories, for this bundle only
  (the record says `dev`; every other bundle is checked as before). Its memories are copied at install. `chi bundle
  status` shows `NAME vX dev → /abs/path`. `chi bundle upgrade NAME` refuses it (it follows its source already; to
  leave dev mode: `chi bundle uninstall NAME`, then `chi bundle install` without `--dev`), as does a plain install
  over it, and `--dev` over a normal install. `uninstall` removes the links and the record, never `PATH`'s files.
  `check PATH` and `test PATH` are unchanged.
- `chi bundle check [PATH] [--fix] [--set KEY=VALUE]` (PATH defaults to `.`) checks it as an install takes it, one
  finding per line, `error|warn|info CODE file[:line]: message (fix: hint)`, then `ok|failed: N errors, N
  warnings`. Exit 1 on any error, 0 otherwise, 2 for usage. It installs and loads the bundle in a temp sandbox
  (HOME, config and state), not in yours, but in chi's own process: the plugin's code runs as written,
  so run it (and `test`) on code you'd install. The codes, in order: `manifest` (a parse error, verbatim; the run
  stops), `hooks-retired` (error: a manifest `hooks:` entry, or `hooks/*.rb` files: class-file hooks are retired,
  hook events from `plugin.rb` with `chi.on`; the run stops), `missing-file`, `unlisted` (warn: a file an install leaves out, by `MemoryFiles`' rules, so a README
  isn't one; with a plugin, a top-level `.rb` its `parts:` don't list), `sha` (a stale or placeholder sha, or a plugin, part or script entry with no sha line; `--fix`
  rewrites the first two and prints `fixed sha FILE → sha256:…`), `unknown-key` (warn: a manifest key this chi's
  parser never reads, so it ignores it, one row per key at its line; the install keeps the manifest, so a newer
  chi reads the key from it with no reinstall, and `chi update`'s re-check names it too), `requires-chi` (this chi doesn't satisfy it:
  error; missing on a bundle with code: warn), `requires-chi-floor` (warn: the plugin or a page script calls an API newer than the
  oldest chi `requires_chi` admits, from `Plugin::Api::SINCE`, or the manifest itself uses a key newer than it, from
  `BundleManifest::SINCE`; an installed bundle gets the unknown-key row but never the floor, as it's the author's fix),
  `trust` (warn: `trust_level: reviewed|trusted` on a
  bundle chi doesn't ship), `clash` (warn: a name chi ships, or one installed from elsewhere; the sandboxed install
  then forces), `install` (each Installer warning, a `needs` one as warn, and each plugin load failure at
  the source `file:line`; skipped while a placeholder sha is unfilled), `registered` (info: each command, tool,
  hook with its priority, init, toolkit, tool source, peer and prompt section), `text` (info: a page that asks chi for text of your sessions, as an install says: [pages.md](pages.md#pages-that-read-text-of-your-sessions)), `panel` (info: each declared `panels:` panel, its slot and which roles see it), `message-action` (info: each `message_actions:` button; error: one this chi leaves out, or whose command isn't the bundle's own, public, `anytime: true` and without `params:`), `start-command` (info: each `start_commands:` command chi web's start page offers; error: one that isn't the bundle's own or is private), `command` (info: the script `chi bundle run` runs; error: one Ruby can't read), `page` (error: a page script Ruby can't read), `privilege` (info: each privilege a panel's `visible_to` names and which roles hold it), `hook-event` (warn: a `chi.on` event chi
  never fires), `require-relative` (warn: a plugin file or part calls `require_relative`, whose file an install doesn't hash, plugin_reload's card doesn't show and a `/reload` keeps its first copy of: list it under `plugin: parts:`), `fail-closed` (warn: a `chi.on(..., on_error: :fail_closed)` in a plugin whose manifest `plugin:` lacks `required: true`, so a load failure would not deny tool calls; not on an installed bundle's re-check), `settings` (warn: a `--set` the manifest's `settings:` rules out, as config.yml's `bundles:` is told), `api` (warn: a `ctx.*` / `chi.*` call or a keyword this chi's API lacks, read from the source with
  Prism against the API's own classes, on a path that never runs too; written on a local `ctx` / `chi` itself, so a
  `s = ctx.sessions` variable isn't followed; a name the plugin guards with `respond_to?` is left; the same for the
  page scripts and [their API](pages.md#what-stays), where `list = runtime.sessions` is followed), `boundary` (warn: a `Samagotchi::` name outside "Stable for bundles"; a shipped bundle's listed
  exceptions aside. On an installed bundle (`chi update`) only a name this chi no longer has is a row: the constant
  doesn't resolve, or the method named isn't there) and `tests` (info: how to run them, or "no tests"). `--set KEY=VALUE` (repeatable, typed as
  `chi --set`) goes to `bundles: <name>:` in the sandbox's config.yml.

### Trying a bundle

`chi bundle try PATH -p TEXT [--model NAME] [--memory NAME] [--mute NAME] [--toolkit NAME] [--thinking LEVEL]
[--set KEY=VALUE] [--json] [--keep] [--timeout SECONDS]` installs and runs the bundle in a temporary config, state
and work directory, then prints a trace of tool calls, notices, questions, the answer, token totals and cost. The
child's working directory is outside your repository, so project memories and `AGENTS.md` / `CLAUDE.md` files in
your current directory aren't loaded. Your hosts, API-key environment variables, Keychain and other runtime
settings are retained, but your configured bundles, hooks, guardrails, memories, appended system prompts and
attached context sources are not copied. Chi installs its shipped `guardrails` and `cost-cap` bundles for the run;
the default cap is $1 and `--set cost-cap.cap=N` changes it. Other `--set KEY=VALUE` entries are typed config
values under `bundles: <tried-bundle>:`; unlike `chi --set BUNDLE.KEY=VALUE`, they are not session settings and
aren't checked against `session_settings:`. `--memory` and `--mute` accept comma-separated names and repeat.
Without `--toolkit` the turn runs on `full`, whatever your `toolkit.default` is, so the bundle's own tools are
declared; `--toolkit lean` shows how the bundle does in a session that doesn't declare them.
`--timeout` defaults to 300 seconds. An ask that no one can answer or a guardrail denial is traced and warned
about without changing the child's exit status; hook questions made with `ctx.ask_user` are invisible in
non-interactive mode. `--keep` retains the temporary sandbox and prints its path and debug log. `--json` writes
one experimental JSON object to stdout and human trace lines to stderr; its keys are `session_id`, `exit_code`,
`answer`, `tools` (`index`, `name`, `args`, `status`, `duration_ms`), `notices`, `cards`, `questions`,
`interactive_blocked`, `used_memories`, `tokens` (`prompt`, `completion`), `cost`, `cost_is_estimate`, `model`,
`sandbox`, `denied` (1-based tool indexes), `stderr_tail` (last 4,000 characters) and `timed_out`. A run past
`--timeout` is interrupted like a Ctrl-C and still prints the trace it got to, with `timed_out: true` (text output:
the trace lines, then `timed out after N seconds` on stderr). That turn keeps its tool calls, as a Ctrl-C does, so
they show with their `args`; a call the interrupt cut short has status `interrupted`. Exit status: 2 for usage,
1 for install/turn failure, a turn a plugin stopped, or timeout, 130 for Ctrl-C, otherwise the child's status.

`try` runs the bundle's code and the model's tools with your real HOME, account and keys. Its temporary working
directory and filtered config do not make untrusted code safe: a plugin, hook or model tool can still access files
and services available to your account. Use it only for code you trust.

Tool arguments are capped to 60 characters in the text trace and 200 in JSON; the text trace shows at most 10 answer
lines, while JSON includes the full answer. Either may contain secrets.

### Listing the models

`chi models` asks every host in `hosts:` for its models, in parallel, and prints the names `--model` (and
`chi send --new --model`, `/model`) takes, one per line:

```sh
$ chi models
gemma-4                          # the default (default.model), first
splash:incoai/Qwen3.8-27B-Splash # another host's id: host:id
openrouter:qwen/qwen3.8-27b
main:served → Qwen3.8-27B-Splash # a host listing one model: what it serves now
small -> box:gemma-small         # an alias and the ref it resolves to
$ chi models qwen                # only the names containing "qwen" (any case)
```

- A host whose own `/v1/models` lists exactly one id also offers `host:served` (printed `host:served → <id>`, its
  host's first name), which follows whatever that host serves; `--model main:served` takes it (see
  [configuration](configuration.md#the-model-a-host-serves-now-served)). A host listing several or none offers none.

- A host's ids declared under `hosts.<name>.models` (see
  [configuration](configuration.md#models-a-host-serves-but-doesnt-list)) come first under that host, listed or not,
  as plain names like any other. They stay when the host fails, and its stderr warning says so
  (`chi models: box: connection refused (its declared ids are still listed)`).
- A default-host id is bare, except one with a `:` (`qwen3:8b`), which is written `<host>:qwen3:8b` so it can't
  read as a host name. An id that an alias of the same name hides is left out.
- Each run lists anew (no cache); `--timeout S` caps the wait for the hosts (default 4 s). A host that fails or doesn't
  answer in time is noted on stderr (`chi models: box: no answer in 4 s`).
- `--format json` prints one object: `default` (and `default_typed` when it was set as an alias), `default_host`,
  `models` (`name`, `host`, `id`, `served: true` on a `host:served` row (its `id` the one the host lists),
  `configured: true` on an id declared under `hosts.<name>.models`,
  `unavailable: true` too when that host failed to list its models), `aliases` (`name`, `ref`, `host`) and `warnings`. The desktop helper's model
  chooser reads it.
- Exit 0 when any host listed its models, 1 when none did (the default and declared names still print), 2 on a
  usage error.

### Updating

`chi update` brings an installed chi up to date and prints one table:

```
component      from   to     status
chi (gem)      0.2.0  0.3.0  updated
system bundle  0.2.0  0.3.0  updated (identity.md stays behind 0.3.0: missed ## Who you are (chi bundle diff samagotchi-system identity.md))
btw            0.1.1         up to date
known-names    0.1.0  0.1.1  updated (merged 0.1.1 into your known_names.md; old copies: chi bundle trash)
coordinator    0.8.0         merged 0.8.0 into your skill_coordinator.md; old copies: chi bundle trash
loop-guard     0.2.0         notes.md stays behind 0.2.0: no merge possible (git not found) (chi bundle diff loop-guard notes.md)
core           0.1.0  0.2.0  updated (+ new-bundle)
infra_tools    1.0.0         skipped (not from chi; 1.1.0 is out: chi bundle upgrade infra_tools)
infra_tools                  warn api plugin.rb:3: ctx.old_name isn't in chi 0.3.0's plugin API (fix: docs/plugins.md has the API)
Chi Helper     0.2.0         up to date (launch file refreshed)
workers                      2 live on 0.2.0: they keep it until restarted (chi sessions restart 2ea8c1f0 91b0d2aa); or they idle out after 30 min with nothing attached
Bundles not from chi are left as they are: their author's next version, or chi bundle upgrade NAME, is what changes them
Also shipped, not installed: dev (mcp, skills, source-links) (chi bundle install NAME)
2 files stay behind (see above)
```

- `--to VERSION` installs exactly that gem version instead of checking for the
  newest release. It must be newer than the running chi; an equal or older
  version is refused.
- `--json` writes the component rows as one JSON array on stdout. Each row has
  `component`, `from`, `to`, `status`, `failed`, `kept`, `merged`, `earlier`, `trash_copy` and `level` fields;
  `kept` is an array of edited filenames left behind, `merged` of those this run
  merged, `earlier` of those an earlier merge's note names, `trash_copy` the full line
  saying where the old copies went (the table says `chi bundle trash`), and `level` is `warn` or `error` on a
  re-check's row (below), `null` on the others. Install progress is written to
  stderr.

- **chi web update notices.** By default, chi web checks RubyGems about 30
  seconds after it starts and every 24 hours after that. Once a stable release
  is at least 24 hours old and newer than both the running chi and the newest
  installed one, the owner's page shows its version and a link to that
  RubyGems release. When the install is unblocked, **Update** installs that
  exact release and opens a progress sheet with component results and any
  edited files kept. A blocked install instead shows the reason and a command
  to copy. After installation, the notice and the sheet's footer offer
  **Restart workers** and **Restart chi web**; the sheet reports worker results
  (a busy worker's refusal says what holds it) and waits for chi web to
  reconnect, and keeps the other restart in reach. The notice is once per version per browser: a reload or a chi
  web restart doesn't repeat it. `update.notify: off` disables checking;
  `update.check_hours` and
  `update.min_age_hours` tune the interval and release age (see
  [configuration](configuration.md#all-settings)). If the gem can't be updated
  in place, the notice gives the blocker and its command instead.
  With `update.auto: install` chi web installs the release by itself once no
  turn runs anywhere, then restarts idle workers and itself (`update.restart`),
  and the notice reads "installs by itself" with no **Update** button. A newer
  chi installed from a terminal gets those restarts too, and no **Restart**
  buttons unless the restart failed or has waited an hour; see
  [Unattended updates](configuration.md#unattended-updates-updateauto).

- **The chi home.** With a [chi home](configuration.md#the-chi-home), a `chi
  update` started on another Ruby first says `updating the chi home (<ruby>)`
  and runs the home's chi update instead (the version check, `--to` and the
  rows are the home's); chi web's **Update** runs the home's too. When the
  chi you typed is older than the home's, it stays as it is: the row `chi you
  typed` says so and how to update it (`older` instead of its version when
  it is too old to say it). Without
  one, the first `chi update` (not `--dry-run`, not under Bundler, and only
  once its own checks passed) records one: of the desktop helper's Ruby and
  the Ruby it runs on, the one with the newer chi, and says `chi home set to
  <ruby> (chi home set to change)`.
- **The gem.** It asks rubygems.org for the newest samagotchi (5 s timeout)
  and, when that's newer, runs `gem install samagotchi` with the gem command
  of the chi home's Ruby, into the home's gems (`GEM_HOME`/`GEM_PATH` set to
  the home's for that one command, and `mise`'s folder on its PATH when the
  home names one, for mise's reshim plugin); without a home, the Ruby chi runs
  on (the real one, not a mise/rbenv/asdf shim; a chi installed under another
  Ruby is a separate install it doesn't touch). Then it hands over to the new
  chi, which does the rest and prints the table. Old
  versions stay installed: running workers and an old `chi web` still load
  files from them, so a `gem cleanup` while they run breaks them (a
  `LoadError`, missing web assets); restart them first. A chi web, an
  attached terminal or a session worker started before the update may not
  reach a worker the new chi starts (403 `bridge_secret`: its Bridge asks for
  a secret they don't send; an older worker's delegate child is one): restart
  chi web, re-attach, and restart the older workers (`chi sessions restart
  ID...`, as the `workers` row says). Offline, the row says
  "couldn't check" and the rest still runs; a failed install fails the row
  and the rest runs on the current version. Under Bundler (`bundle exec`)
  the row says `bundle update samagotchi` instead.
- **The system bundle** normally updated itself when the new chi started;
  the row says what it did.
- **Shipped bundles**: each one you installed from chi (`chi bundle install
  NAME`) is upgraded when chi ships a newer version. Memory files get the
  3-way merge of `chi bundle upgrade`: an unedited file is updated, and an
  edited one that the new version also changes takes a text merge, with the old
  file in the bundle trash and `merged 0.8.0 into your FILE` in the row. A real
  conflict, no `git`, or no recorded base keeps your file untouched, and the row
  says `FILE stays behind 0.8.0:` with why and what it missed (up to three headings
  and a count, or `2 places`). `chi bundle diff NAME FILE` shows your changes, the new version's changes and the clash
  headings; `--full` prints the whole texts. `chi bundle upgrade NAME --force` takes the bundle's, with a copy of yours in the bundle
  trash first. A later run retries such a file at the same version: its row reads
  `0.8.0  merged 0.8.0 into your FILE` when it merges, and names it as behind when
  it doesn't. So does a file left for the bundle's next version (it matches its old
  base), or one the retry can't read, and the row never says `up to date` while a file
  stays behind. Once a file has the bundle's bytes it isn't behind, however it got
  them. A file marked by an older chi
  merges normally when its recorded base is a version chi shipped (an installed
  samagotchi gem still has it). Otherwise that base may be your own text, so it merges only if the bundle takes out or
  rewords no line it still holds. If it does, chi can't tell whether the file holds
  edits of yours, says so, and the file stays behind until resolved by
  hand, with `--agent` or with `--force`; the retry can't fix that. Every merge
  leaves a note on the file's record, since a worker's reaches only the log and an
  automatic update's rows may be read by no one. `chi bundle status` shows it while it
  exists. A `chi update` row names an earlier one (`up to date (merged 0.8.0 into your
  FILE on 2026-11-05 14:03; …)`), and a row printed to you ends the note for what it
  printed, that run's own merges included; so does `chi bundle upgrade`, which prints
  the merge itself, and `--force` replacing the file. A dry run and an automatic update
  (`update.auto`) show it and leave it, and so does a failed row or one with no place
  for it (a skipped system bundle). A memory that can't be read at a
  newer version fails that bundle's row with the file's name. Rules, the plugin and scripts are replaced, and an
  older install's class-file `hooks/` removed. One
  whose bytes are neither what the install recorded (nothing recorded counts as edited) nor the new version's is
  edited: the row says `replaced edited hooks/x (a copy goes to the trash first)` (`would replace` in the plan), and
  a copy goes to the bundle trash first (`chi bundle trash`; `hooks/x`,
  `guardrails/x`, `plugin/x`, `scripts/x` inside the dir).
  A bundle of the same name from elsewhere (a zip, git) is skipped ("not from
  chi"), a newer installed one is left, one whose new version needs a newer
  chi is skipped, and bundles you didn't install stay uninstalled.
- **Bundles not from chi** are never changed, but the chi the update leaves
  checks what is installed of them (the plugin and rules as they are,
  not their source, which may be gone) with `chi bundle check`'s own checks,
  and each warning or error is a row under the bundle's name: `requires_chi`
  ruling this chi out, a plugin that no longer loads, a hook on an event
  chi no longer fires, a `ctx`/`chi` call or a page script's call the API lacks, a page script Ruby can't read, a reference to chi's
  internals that this chi no longer has (`Samagotchi::OldInternal::Thing is gone from this chi, so this bundle may
  fail` — a name that still resolves gets no row, so a bundle reaching `Samagotchi::Log` isn't warned about on every
  update), a name chi now ships, or a rule or plugin edited since it was installed (it
  doesn't load). What only an author can act on (shas, unlisted files, tests, a
  missing `requires_chi`, its floor, `trust_level`) is left out, and so are
  profiles. A clean bundle gets no row beyond its `skipped (not from chi)`.
  - **They fail nothing:** an error row too has `failed: false` and leaves the exit
    status 0, chi web's **Update** and `update.auto` done. A warning repeats on
    every run until the bundle changes, and a second run still says `everything is up to date`.
  - **Each runs in a child process**, with your config.yml `bundles: <name>:`
    settings in a sandbox: its code runs, as in any session. One that exits or
    doesn't answer in 30 s is an `error check` row of its own; the rest go on.
  - **Under the new chi:** the check runs in the update handed over to, so the new
    API is what it's held against. When that hasn't happened, a row says
    `external bundles … not checked (…)` instead of an answer about the old
    API: `--dry-run` with a newer gem to install (without one, a dry run checks,
    against this chi), and a gem installed with no way to hand over (run `chi
    update` again). A failed gem install checks against this chi, since it stays.
  - `--no-bundles` (`update.bundles: false`) leaves these out too: no check, no question to a git host (below), no row
    but `bundles skipped`.
- **A newer version of a bundle not from chi:** for one installed from an `https://`, `http://` or `file://` git
  address, `chi update` asks that address for its version tags (`git ls-remote`; `v1.2.3` or `1.2.3`, no
  pre-releases). When the highest is newer than the installed version, the row names it and the command:
  `skipped (not from chi; 0.2.2 is out: chi bundle upgrade chi-nah)`. For one installed from a tag (`URL#v0.2.0`) the
  command is `chi bundle upgrade URL#v0.2.2`, since the plain name would install the old tag again. The last line
  then reads `everything is up to date; 1 outside bundle has a newer version`.
  - A host that isn't reached or is too slow gives `skipped (not from chi; couldn't look for a newer version)`, never
    a failed row. Each address has 5 s, all of them together 10 s; the rest aren't asked.
  - It never asks you for a password: an address that needs a login your git credential helpers don't have counts as
    not reached. SSH addresses aren't asked, nor is an address your git config turns into one (`url.….insteadOf`).
  - `--dry-run` asks too; an automatic update (`update.auto`) doesn't.
  - It can't tell whether the new version runs on your chi: `chi bundle upgrade` refuses one that doesn't before it
    writes anything.
- **Bundles installed by an older chi** have no kept `manifest.yml` (it didn't
  keep it), so chi reads what their install recorded, and a manifest
  key that chi didn't know (`block_renderers:` before 0.151.0) is missing. Where
  chi has the bundle's own manifest at the installed version, the update keeps it,
  once: a shipped bundle from chi's shipped copy (`up to date (kept its manifest)`;
  the system bundle at the next chi start), a bundle from a folder or a zip/tar
  that is still there from it (a `kept its manifest` row; the archive is extracted
  and the extract removed). Only when the source is what's installed: the same
  name and version, the same manifest values as the install recorded (a key the
  older chi didn't know aside), and the same memories, plugin, hooks, scripts and rules. A git source
  isn't cloned: the row names the command,
  `installed by an older chi, which didn't keep its manifest: chi bundle upgrade NAME reads it again from URL`.
  A source that's gone or doesn't match gets its own row (why, and what to run: for
  a gone one, `NAME's recorded source S is gone: chi bundle upgrade <path or URL of a copy>`). The
  same goes for a record an older chi rewrote after a newer one kept the manifest
  (`an older chi rewrote its record after the install, so its manifest.yml may be an
  earlier version's`). `--dry-run` says `would keep its manifest` and writes nothing.
  An edited `manifest.yml` isn't kept over: its row says so (`chi bundle upgrade
  NAME`). These rows are warnings and fail nothing; `chi bundle status NAME` says the
  same on its `Manifest:` line.
- **Profiles** (`core`, `dev`): an installed one installs the bundles a new
  chi added to it (`updated (+ name)`), even at the same version, and retries
  one that failed before; one you uninstalled stays out. See [Bundle
  profiles](memory.md#bundle-profiles-core-and-dev).
- **The desktop helper** (macOS, with the desktop bundle; without it the row names
  `chi bundle install desktop`) is rebuilt and restarted only when its Swift
  sources changed; otherwise only its launch file is refreshed (a newer chi or
  other terminal settings). It keeps the Ruby, chi and PATH the helper runs (a
  PATH is filled in only when the file has none): `chi desktop install --force`
  and `chi desktop upgrade` bake this shell's (the chi home's boot, when there
  is one). A refresh drops `RUBYLIB` from the launch file, and `GEM_HOME`/`GEM_PATH`
  once it boots the chi home. A helper whose Ruby or chi is gone
  is reported as failed, naming `chi desktop install --force`. `chi desktop refresh`
  does this part alone. See
  [Desktop helper](desktop.md).
- **Running processes** are reported, never stopped. A live worker keeps its
  chi until it is restarted: `chi sessions restart ID` (one from before
  restarts: `chi sessions stop ID`, and the next prompt starts it on the new
  chi); it exits on its own only when nothing is attached (no web tab, no
  terminal, no reminder) and `session.idle_exit_minutes` pass (never with 0).
  A new or woken worker always starts on the newest chi installed. A running
  `chi web` (on the port it was started with, else `web.port`) on an older chi needs a restart (Ctrl-C, then `chi web`):
  its page says so too. With `update.auto: install` it restarts by itself once no turn
  runs ([Unattended updates](configuration.md#unattended-updates-updateauto)). One from before workers started on the newest chi
  also starts its new sessions on its own version until then (the row says so).

`--dry-run` shows the table with "would update" and changes nothing. It is
this version's view: bundles that only a newer gem ships newer show up once
that gem is installed (the real run installs it first and hands over).
`--no-gem`, `--no-bundles` and `--no-desktop` leave a part alone for one run;
`update.gem`, `update.bundles` and `update.desktop: false` in config.yml turn
one off for good. It exits 0 when nothing failed (merged edits, files that stay behind and skips are
fine), 1 when a part failed, 2 on a usage error. A second run changes nothing
and ends with "everything is up to date", or with `N files stay behind (see above)`
when some do.

One update runs at a time per chi home, chi web's included. A second `chi update` says
`another chi update is running` and exits 1; `--dry-run` always works.

From a checkout it refuses (`git pull`, or `chi bundle upgrade NAME` for one
bundle). After a gem update, the first interactive start of the new version
(`chi`, `chi web`; not `-p` or `--non-interactive`) says in one line when
bundles or the helper can be updated.

### Durable schedules (`chi schedule`)

A schedule is a prompt with a clock, kept in
`~/.local/state/samagotchi/schedules.json` and fired by a **tick** that needs no
worker: cron, systemd, `chi schedule tick`, or chi web's hub when
`schedule.auto_tick: true`. How it works, what "busy" means and the DST caveat:
[Scheduling](scheduling.md). This machine only — `chi --remote studio schedule
list` exits 2.

```
# the daily coordinator, every Monday 09:00 local, each run a fresh link of the chain
chi schedule add --session 3f9a1c2e --weekday 1 --time 09:00 -m "Audit the open PRs" --title "Monday audit"

# every 30 minutes, as a turn in the session itself
chi schedule add --continues 3f9a1c2e --every 30m --mode same -m "Check the build"

chi schedule list                # id  name  mode  recurrence  next due  target  [skips 3 of 12 (≈1 h at a 5 min tick)]
                                 # then "2 disabled, not shown: chi schedule list --all" when it leaves some out
chi schedule list --all --format json     # the disabled ones and the fired one-offs too
chi schedule show 4b7e9a         # the entry in full: anchor, head, prompt, counters, where its prune waits, its last 20 outcomes
chi schedule tick                # fire everything due; quiet when nothing is
chi schedule tick --dry-run      # print what would fire, change nothing
chi schedule run-now 4b7e9a      # fire it now, whatever its next_due says
chi schedule disable 4b7e9a      # stop it, keep it in the file
chi schedule enable 4b7e9a
chi schedule cancel 4b7e9a       # delete it (by id, a unique prefix, or its title)
chi schedule edit 4b7e9a --weekday 2 --time 08:30   # change it in place: only the flags given
chi schedule edit "Monday audit" -m "Audit the open PRs and the queue" --max-skips 24
chi schedule add --session 3f9a1c2e --every 5m -m "Check in" --if "$HOME/.local/bin/anything-to-do"
chi schedule edit 4b7e9a --no-if     # fire at every occurrence again
```

When the schedule a cancel removes was what kept a pruned chain reachable from its first
session, `cancel` prints one more line on stdout naming the chain's newest link to send to
from then on, and still exits 0 ([scheduling.md](scheduling.md#keeping-the-chain-short)).

Every `list` row names its schedule: the `--title` it was given, or, when it has
none, the first 30 characters of its prompt in quotes with `…` where it is cut
(newlines and runs of spaces become one space). The name column is padded to the
widest name among the rows printed, so the columns after it line up. `--format json`
carries `title` as it is stored (`null` with no title) and the whole `prompt`, and the
quoted stand-in only as `name`; with it `state` (`on`, `firing`, `off`) and `off_reason`
([scheduling.md](scheduling.md#skip-not-failure)). The `list_schedules` tool names a
schedule the same way. An entry of `schedules.json` that doesn't read isn't a row: one line
after the rows counts them and names the first five ids, "2 schedules can't be read (e1f2a3b4,
…): chi schedule cancel ID removes one" (one with no id: "fix or remove it in schedules.json");
under `--format json` that line goes to stderr and stdout stays the JSON list.

`add` needs a target (`--session ID`, or `--continues ID` for the same session)
and exactly one recurrence kind — `--every 45m|2h|1d`, `--weekday 1..7` with
`--time HH:MM` (local wall clock), or `--date 2026-11-20T09:00` — plus `-m|--message|--prompt TEXT`.
`--title` names it, `--mode chain|same` picks the mode (chain by default),
`--catch-up once|none` what an overdue entry does, `--keep-links N` how many chain
links stay behind the head (`0` keeps all), and `--max-failures` / `--max-skips`
how many consecutive failures or busy targets disable it. `--if CMD` gates each
firing on a shell command run in the session's folder first: exit 0 fires, 1 to 125 is
a quiet "not needed" (the next occurrence, nothing counted), anything else a failure
([Conditions](scheduling.md#conditions---if)); it is yours alone: inside a chi session
`--if` and `--no-if` exit 2, and the line after `add`'s says every ticker must be newer
than 0.189.0. A blank or over-16-KiB
prompt, two recurrence kinds, a `scratch` target, a `--weekday` without
`--time`, and `--if` on a `--date` one-off (or a blank, multi-line or over-1-KiB
CMD) are all refused with exit 2.

`edit ID` changes a schedule in place and prints its updated `list` row: `--title`,
`-m|--prompt`, one whole recurrence (as `add`'s: `--time` alone is refused),
`--catch-up`, the three budgets and `--if CMD` / `--no-if` (not both), checked as `add` checks them; only the flags given
change, and the skip and failure counters, `enabled` and the history stay (it adds one
`edited` row naming the fields). The session and the mode don't change: `--session`,
`--continues` and `--mode` are refused ("cancel it and add a new one"). A new
recurrence starts its clock now, as `add`'s does, and is refused while a firing is in
flight ("a run is in progress; edit the time after it settles", exit 1); a prompt,
title or budget edit then applies to the next firing. A spent `--date` one-off stays
disabled after an edit: `chi schedule enable` it. No flag to change, or only values the
schedule already has, exits 2 ("nothing to change"), as does an edit that would make it
say what another schedule of the chain says (its new title, or its new prompt and
recurrence); a missing id exits 1.

`tick` prints one line per entry it touched (`fired`, `skipped`, `missed`,
`failed`, `not-needed` for a condition that said no, or `would fire` under `--dry-run`), with the reason; nothing due prints
`no schedules due`, and a tick that finds the lock held by another prints `no
schedules due (another tick holds the lock)` — both exit 0, so a crontab line
that runs every five minutes is quiet. `run-now`, `enable`, `disable` and `cancel`
take the id, a unique prefix of it, or the title (`chi schedule enable coordinator-heartbeat`);
a missing one exits 1, an ambiguous one 2 naming the matches.

Point cron at it (see [Scheduling](scheduling.md#running-the-tick) for systemd
and launchd), or turn on `schedule.auto_tick` and let chi web's hub tick every
`schedule.tick_interval_minutes` minutes; the lock covers both, so they never
fire twice.

The model can register its own schedules with `schedule_task` (defaulting to the
session it is in), list them with `list_schedules` and stop them with
`cancel_schedule`. A participant's turn is refused all three: like
`register_reminder`, `schedule_task` and `cancel_schedule` are owner-voiced, and
`list_schedules` reads the owner's schedules.

## Flags

Samagotchi exposes one flag that feeds a prompt (`-p`, `--prompt`) and one that
controls exit behavior (`--non-interactive`); `--resume` composes with both.
Every flag takes its whole name, as the subcommands' flags do: an abbreviation (`--verb`, `--mem x`) is an
invalid option (exit 1).

| Flag | Purpose |
|------|---------|
| `-p`, `--prompt TEXT` | Run `TEXT` as the first turn, then stay attached to the session (`-p` feeds **and** runs); with `--non-interactive`, one turn and exit. |
| `--non-interactive` | Run the `-p` prompt as one turn in this process, then exit: no worker, no TUI (sets a high iteration cap; implies `--no-interrupt`). Harmless no-op when given without `-p`. |
| `--resume SESSION_ID` | Load a prior session's history instead of creating a fresh one. |
| `--attach SESSION_ID` | Attach to a session's worker, waking one if it has exited. |
| `--remote NAME` | Before a session command (`chi --remote studio send …`) or the run flags (`chi --remote studio --attach ID`, `--resume ID`, `--dir DIR -p TEXT`): run it against that remote's sessions, through its chi web; beats `CHI_REMOTE`. Commands and flags that run on this machine only exit 2. See [Remote sessions](#remote-sessions). |
| `--dir DIR` | With `--remote`: a new session's folder on that machine, its absolute path (required for a new session there). Without `--remote` it exits 2: cd there instead. |
| `--model NAME` | Use this model for the run (overrides the configured default and a resumed session's model). `host:served` (`main:served`) is whatever that host serves now, checked at each turn's start (configuration.md, "The model a host serves now"); `/model main:served` moves a session onto it. With `--resume ID -p TEXT --non-interactive`, a thinking level or context budget the model can't take is fitted for that run only: stderr says so (`… (this run only)`) and the session keeps its own (a `--thinking` or `--llm-context*` typed with it is saved as typed, and a typed `--thinking` wins over an alias's own level). A new session whose host doesn't list the model says so; so does a `--resume ID … --non-interactive` run, on stderr. |
| `--thinking LEVEL` | This session's own thinking level: `off`, `minimal`, `low`, `medium`, `high`, `xhigh` or `max`, saved in the session and first in the order (`default` unsets it). On `--resume` or `--attach` it is set at once, through a `/thinking` on an attached worker. With `chi web` it is instead the default for the sessions its workers run, below a session's own (as env `SAMAGOTCHI_THINKING_LEVEL` is). See "Thinking" in configuration.md. |
| `--toolkit NAME`, `--tool NAME`, `--no-tool NAME` | A new session's toolkit, the tools its prompts declare: `full` (every built-in and plugin tool), `lean`, `child`, one of config's `toolkit.kits` or a bundle's (without `--toolkit`: config's `toolkit.default`, `lean` when unset), with tools declared on top of it (`--tool`) or left out (`--no-tool`); both repeatable, a comma list too. Saved in the session as given; a respawned worker, a fork and a continue keep it. Ignored with `--attach`/`--resume` (one line, as `--memory`); `/toolkit` changes it. Not on `chi web` (config's `toolkit.default` covers its sessions). See [Toolkits](configuration.md#toolkits). |
| `--parent-answers LEVEL` | A new session's own `guardrails.parent_answers` (`hard`, `standard` or `soft`): what a parent agent may answer on its questions. It may only tighten config.yml's: the stricter of the two applies, and a looser one is saved as given with a warning (`--parent-answers soft is looser than config.yml's guardrails.parent_answers: standard; standard applies`). Saved in the session; a respawned worker, a fork and a continue keep it, a `delegate` child takes its parent's. Ignored with `--attach`/`--resume` (one line, as `--toolkit`); refused with `chi web`. Only you loosen it: `/parent-answers` in the terminal or the web. See [Guardrails](guardrails.md#answers-from-a-parent-agent). |
| `--set KEY=VALUE` | A setting for a new session (repeatable; a later one of the same key wins). A core key a session may set (`recap.enabled`, `recap.sentences`, `session.unanswered_minutes`) is typed by the key and goes first, over the CLI, env and config.yml: `--set recap.enabled=false` turns the idle recap off for this session; a value it doesn't take (`recap.enabled=maybe`) or a key no session sets (`guardrails.mode`) is an error, exit 2 (see [Per-session settings](configuration.md#per-session-settings)). Any other name is a bundle's `BUNDLE.KEY`, laid over config.yml's `bundles: <bundle>:` in what the bundle's plugin reads (`ctx.settings`): `--set cost-cap.cap=3`. The value is typed simply: an integer (`3`, `-1`) or a decimal (`2.5`, `.5`, `1e1`) is a number, `true`, `yes` and `on` are true, `false`, `no` and `off` are false (any case, as in config.yml), anything else stays the text as given (`010`, `0x10`, `3:30`, `y`, `null`), and so does every value of a key the manifest types `string`. For cost-cap, `0`, a negative number or `off` is no cap. Only a key the installed bundle's manifest lists in `session_settings:` is taken, with a value of the type it gives the key: a bundle that isn't installed (or whose plugin doesn't load), a key it doesn't list (a record installed before the bundle listed it says to run `chi update` or `chi bundle upgrade NAME`), a value of another type (`--set cost-cap.cap=five`), or another shape (`--set foo`, `--set a.b.c=1`) is an error naming what it takes, exit 2, nothing started. Saved in the session; a respawned worker, a fork and a continue keep it, a delegate child doesn't. Ignored with `--attach`/`--resume` (one line, as `--toolkit`); refused with `chi web`. See [Per-session settings](plugins.md#per-session-settings). |
| `--bundle NAME` | Start a new session with a bundle that config.yml's `bundle.on_demand` leaves out (repeatable; a comma list too). A name that isn't installed is an error, exit 2; a bundle that is in anyway is fine. A `--set BUNDLE.KEY=VALUE` brings its bundle in too. Saved with the session; ignored with `--attach`/`--resume` (one line, as `--set`): type `/bundle NAME` there; refused with `chi web`. See [Bundles on demand](configuration.md#bundles-on-demand). |
| `--profile NAME` | Prompt profile (`qwen36` or `gemma4`) for every model in this run, over config and the server's template (same as `--model-profile`, env `SAMAGOTCHI_MODEL_PROFILE`). See "Prompt profile" in configuration.md. |
| `--memory NAME` | Preload a memory entry into the system prompt (repeatable; a comma list too). Merged under the config.yml `memories:` baseline. Stored on the session; a fork and a continue keep the list too. A fork leaves out reserved `system/delegated` so it does not become a delegate. |
| `--append-system-prompt FILE` | Put `FILE`'s text into the system prompt, after AGENTS.md and before the memory indexes (repeatable; relative to the shell's directory). Added after the config.yml `append_system_prompt:` list. A missing or unreadable file is an error, exit 1. Saved in the session, so a respawned worker, a fork and a continue keep it; ignored with `--attach`/`--resume` (one line, as `--memory`). See [Appended prompt files](configuration.md#appended-prompt-files). |
| `--mute NAME` | Hide a memory from this session (repeatable; a comma list too): its index line is not in the prompt, `memory_read` refuses it, the identity auto-load skips it, and it is dropped from the preloads (config baseline or `--memory`). A name matches in both scopes (`gh-helper`, `project/gh-helper` and `gh-helper.md` all hide `gh-helper`). A fork and a continue keep the list. Nothing on disk changes. See [Muting a memory](#muting-a-memory). |
| `--llm-context LAYERS` | This session's own LLM context strategy: `none`, or layers such as `stale` or `stale,forget` (comma, space or `\|` separated). Saved in the session, before the model's `llm_context_strategy`. With `--resume` it is set on the resumed session; on an attached or resumed worker it runs as `/llm-context` before the first prompt (after `--model`'s `/model`). A value that isn't one is an error before anything starts. See "LLM context: a session's own strategy" in configuration.md. |
| `--llm-context-apply RULE` | This session's own apply rule: `payoff`, `next_request`, `turn_end` or `hard_edge`. |
| `--llm-context-budget TOKENS` | This session's own context budget: `64000`, `64k` (4k to 10M), or `off` (wins over the model's budget). |
| `--llm-context-cut WHEN` | When chi shortens old tool outputs by itself in this session: `window` (the default: when the model's window is full), `budget` (at the budget too) or `off`. See "LLM context: chi's own cut" in configuration.md. |
| `--no-interrupt` | Raise the tool-call limit to 1000 iterations for long tasks. |
| `--no-default-input` | Skip the default input (`SAMAGOTCHI_DEFAULT_INPUT`) typed into a new session's first prompt. |
| `-v`, `--verbose` | Log at debug level (raw LLM responses, tool call/result payloads). Attached, the terminal shows this session's debug records above the prompt as they come, and a worker this chi starts logs at debug too; a worker that was already running keeps its own level (a one-line note says so). `chi web -v` logs at debug too (its `/api/` requests among them) and so does every worker it starts from then on (a new session, a wake, a restart: they all take `SAMAGOTCHI_LOG_LEVEL=debug`, `Config.cli_env`), into the same log; a worker already running keeps its level. With `--non-interactive`, every log record goes to stderr too. This machine only (exit 2 with `--remote`). |
| `--version` | Print `chi <version>` and exit (`chi self` shows it with the paths). |

Every setting in the config registry (`lib/samagotchi/config.rb`) that exposes a CLI
flag also works as `--kebab-case VALUE`, e.g. `--server-host`, `--server-port`,
`--read-truncate-at-bytes`; an on/off setting is `--[no-]kebab-case` with no value
(`--context-status`, `--no-context-status`). `chi --help` lists them all.

**Which loop runs.** There is no backend flag: the model's host's `api:` decides. A host whose `api:` has
a chat adapter runs `LLM::ChatLoop` — `api: openai` through `LLM::OpenAIChat` (`/v1/chat/completions`,
streamed; a remote provider via `url:` and `api_key_env:`) or `api: anthropic` through
`LLM::AnthropicMessages` (`/v1/messages`). A host without either runs an older loop that a later release removes:
see [Model Server API](configuration.md#model-server-api). `/model` and `--model host:model` switch
hosts, and the loop with them.
`--backend`, `SAMAGOTCHI_BACKEND` and a `backend:` key were removed (`backend:` warns
as an unknown key).

### Entrypoint scenarios

| Command | Behavior |
|---------|----------|
| `chi` | Start a fresh session in a worker and attach to it. |
| `chi -p "refactor this"` | Start a session in a worker, send the prompt, **stay attached**. |
| `chi -p "refactor this" --non-interactive` | Run one turn in this process, save, **exit** (no TUI, no worker). |
| `chi --non-interactive` | Harmless no-op exit; no session created, no error. |
| `chi --resume ID` | Resume session `ID` in a worker (or join the worker already running it) and attach. |
| `chi --resume ID -p "next step" --non-interactive` | Resume `ID`, run the prompt, save, exit. |
| `chi --resume ID -p "next step"` | Resume `ID`, send the prompt, **stay attached** to that session. |
| `chi scratch [-p ...] [--non-interactive]` | A new session, attached (or one turn with `--non-interactive`), deleted when it ends. |

Notes:

- Attached `chi -p …` with stdin not a terminal (a script, an agent's shell)
  leaves when its input ends and the turn is done. Exit status: 0 the turn
  ended, 3 a question or an approval waits for an answer (stderr gets the
  whole question as `chi send --wait` prints it, with the
  `chi answer ID --question QID --option N` command; the worker keeps it
  open, and `chi answer` or the web answers it), 1 the turn failed, was
  stopped (by a bundle such as loop-guard, or by a Stop; the `■` line says
  which), ended with no answer (stderr: `chi: the model gave an empty answer`, as with
  `--non-interactive`) or the worker went away. For a
  script, `chi send --new --wait` is the better entry point: stdout holds the
  answer alone (see [Starting a session](sessions.md#starting-a-session)).
- `-p` always feeds **and** runs the prompt; there is no feed-and-edit variant. To
  prefill (edit, not execute) a new session's first prompt, use the
  `SAMAGOTCHI_DEFAULT_INPUT` environment variable instead.
- Prompt history (↑) is one file shared by every session (see [Persistent Prompt
  History](#persistent-prompt-history)); `--resume` preserves the session's prior
  messages as turn context (a `-p` run on a resumed session never clobbers its
  conversation).
- Non-interactive runs (`-p` with `--non-interactive`, or bare `--non-interactive`)
  print only the final result output on stdout — no spinner, status line, or prompt.
  Everything else goes to stderr: the `Session: ID` line first, before the turn;
  retry lines and hooks' notices as they come, the after_turn hooks' ones
  (source-links' `sources:`) after the answer; and the error of a failed turn,
  then `chi: the session is kept with your prompt; continue it with: chi
  --resume ID` (exit 1). A turn the iteration limit (`turn.max_iterations`)
  cut short prints what the model wrote so far, then `chi: the iteration limit
  (N) was reached before the turn finished; continue it with: chi --resume ID`
  on stderr (exit 1). A turn a bundle or a hook stopped (loop-guard, cost-cap,
  work-cap) prints nothing on stdout, and as the last line on stderr `chi: the
  turn was stopped by loop-guard: <why>; continue it with: chi --resume ID`
  (exit 1; a scratch session has no `continue it` part). Ctrl-C saves the session with the prompt and a
  cancel note and exits 130.
  Nobody can answer there: an approval is denied, and a question the model
  asks (`ask_user_question`) is dismissed at once (one line on stderr), never
  read from stdin. The model is told no one could answer (a non-interactive
  run), not that you dismissed it, and finishes its reply.

### Scratch sessions

`chi scratch` is plain `chi` for a session you won't keep: a quick question, a
try-out. It takes the run options (`-p`, `--non-interactive`, `--model`,
`--profile`, `--memory`, `--mute`, `-v`, …); `--resume` and `--attach` are
refused. Its first line says it is a scratch session.

- It runs attached, on a worker of its own. Ctrl-D, `/detach`, `/exit` and a
  second Ctrl-C all end it: the terminal stops the worker and deletes the
  session (`Scratch session deleted.`). `/archive` is refused. The lines typed
  are not added to the prompt history. With `-p … --non-interactive` it is one
  turn in this process, and the session is deleted as the run ends.
- Cleanup stops the background tasks it started when their process identity can
  be verified; unverifiable or unreadable tasks are left alone and logged.
- The worker deletes the session too once its terminal is gone (no terminal
  stream left for about 28 s, twice the terminal's reconnect retries, so a
  dropped stream that reconnects keeps it; or none came within 30 s), so a
  closed terminal window or a `kill -9` of the terminal leaves nothing: a turn
  still running then is cancelled first. Another client's stream never keeps
  it. It refuses `chi sessions restart`.
- It never shows in `chi web`, and only its terminal uses it: `chi send`, the
  web's routes (a tab opened at its id too: its page and stream answer 409
  `scratch`), `chi --resume` and `--attach` refuse it (exit 1), in one
  wording: "that's a chi scratch session: only the terminal that started it
  uses it (a leftover one is deleted at the next sweep: chi sessions clean)".
  A session left behind when both died is marked `"scratch": true` in its
  session.json: `chi sessions list` shows it as `[scratch]`, and the next
  sweep or `chi sessions clean` deletes it.
- Memories are read and preloaded as usual, but nothing is saved: `memory_write`
  answers "scratch session: nothing is saved", and `write`/`edit` into the
  memories folder are denied (a guardrail, rule `scratch-session`). `execute`
  can still write files anywhere, memories included.
- An approval offers only "Allow once" and "for the session", and a session
  approval is kept in memory, not in the approvals store; approvals stored
  before still apply.
- No child sessions: the `delegate` tools are not offered, and a plugin's
  `ctx.sessions.fork` (btw's side session) refuses, since they would outlive it.
  Nor is `send_note`, whose note would stay in the other session.

### Sharing a session

Two different things share a session: several terminals and the Web UI
attached to one worker, and `chi share`, which invites other people,
participants with a link of their own (see [Participants](#participants)).
This section is about the first.

Plain `chi` runs the session in a background worker and attaches the terminal
to it; every interactive `chi` does (plain, `-p`, `--resume`, `--attach`). A worker's session can have any number
of UIs at once: the Web UI and attached terminals (`chi`, `--resume`,
`--attach`). They all see the same turns as they happen, and any of them can send
a prompt, also while a turn runs (it merges into that turn as steering: the model
is told it is a steer and who sent it). Steering waits for the model's next step
and cuts nothing; a `task_wait` or `delegate_result` the model is blocked in ends early for it (the task or child keeps running), and a running `execute` command moves to a background task once it has run 3 s. `/cut TEXT` in a terminal or the web composer (or `chi send --cut`) asks for a cut:
once the model has streamed only thinking for `steer.cut_after` seconds (per host/model: `steer_cut_after`; default
20), now or while your message waits, that generation is cut and the step starts again with your message, marked
`↪ cut in for your message` (see
[configuration.md](configuration.md#messages-during-a-running-turn-steer-and-cut)). `/queue TEXT`
(terminal or web composer, or `chi send --queue`) keeps TEXT for after the turn: it runs as a turn of its own once the running one ends. The
first answer to an `ask_user_question` wins; the other UIs close their widget.
An empty answer dismisses the question in every UI. The model is then told
not to go ahead with what it asked about, or change anything else, and to wait.

In an attached terminal:

- Ctrl-C cancels the running turn or stops the running `!command` (whoever
  started it) and leaves what you typed in the prompt. At an idle prompt it clears the line; a second Ctrl-C within
  2 s, Ctrl-D or `/detach` detaches. The worker keeps running; the detach line
  prints `chi --attach ID` to come back.
- `/exit` (also `/quit`, `exit`) detaches and asks the worker to exit now, so it
  doesn't wait out the idle timeout. It stays up while something still needs
  it, and the detach line says what: a turn is running (Ctrl-C cancels it
  first), prompts are queued, a continue offer is pending, another UI is
  attached, or reminders are set. When every hold is something you can stop —
  reminders, a background task it watches for a [finish wake](internals/background-tasks.md#finish-wake),
  a delegate with a live worker — it asks instead of refusing, even when that
  is all there is:

  ```
  This session still has:
    • 2 reminders: api_health (every 20m), git push (every 5m)
    • 1 background task: rails s (2m)
    • 1 delegate: c1c1c1c1 "Fix the composer" (running a turn)
    1. Keep running in the background (detach)
    2. Stop them and exit
    3. Back to the session
  ```

  1 is today's detach. 2 cancels the reminders, stops the tasks the same way
  `task_stop` does and stops the delegates the same way `chi sessions stop ID`
  does, then exits as `/exit` does; the line names what it stopped (a child a
  terminal owns, or a task that can't be stopped, is left running and logged).
  Each entry says what it is: a reminder its schedule (`every 20m`, `every 1h`,
  with `, due now` when its next turn has already come), a task how long it has
  run, a child its title and what it is doing. 3 keeps the prompt open, and the
  next `/exit` asks again; Ctrl-D, `/detach` and a line the ask doesn't
  understand are not answers to it (Ctrl-D detaches, a stray line is re-asked).
  A delegate counts only for this ask: it never holds the idle exit, so 1 leaves
  it running and the worker idles out as usual. `/exit --delete` and `/archive`
  don't ask — with nothing else holding the worker, a running child does not
  stop them, as before. A web tab you just closed can count as
  attached for about 30 s. When the worker exits, `chi --resume ID` or
  `chi --attach ID` starts a new one with the conversation. Before it exits
  (here and on the idle exit) the worker writes the session's recap if
  anything new was said, which takes a few seconds; the terminal doesn't
  wait, and an attach or `chi send` meanwhile starts the next worker once it
  is gone. A worker from an
  older chi can't be asked; the line says to use `chi sessions stop ID`.
- `/exit --delete` (also `/quit --delete`, `exit --delete`) does the same and,
  once the worker has agreed to exit (without writing a recap), deletes the session for good. When the
  worker stays up, nothing is deleted and the line says why.
- `/continue [TASK]` goes on in a new session, in the same window: this one is archived, and with a TASK that is the
  new session's first message, which runs (`/continue fix the login page`). It is what the page's `continue →` does,
  refused when that is (a turn running, a question open, a message queued; the line goes back into the prompt); the page's composer takes it
  too. See [Session chains](sessions.md#session-chains).
- The prompt stays open while a turn runs; see [Typing during a turn](#typing-during-a-turn).
- `/model`, `/models`, `/guardrails`, `/more`, `!rollback` and `!commands` run in the
  worker, and every UI sees their output; `/stats` and `/recap` work too. The
  Web UI's composer takes the same commands, and so do `-p "/model x"` and
  `chi send -m "/model x"`. A `/word` the session doesn't know (a path, a
  typo) goes to the model as a prompt; a one-word `/word` that no command
  answers (`/modle`) is not sent: the UI prints `Unknown command /modle. Did
  you mean /model? /help lists the commands.` (the "Did you mean" part only
  when a name is close; with bundles out of the session it names them last).
- A `!command` runs between turns, one at a time (at 120 s it moves to a background task, below). Every UI
  shows it as soon as it starts, the web with `running…` until its output is
  there, a tab you open or reload meanwhile too. What you send during it waits:
  another command says `(queued: runs after this command)`. Ctrl-C in a
  terminal, or Stop on its bubble in the web, kills it: what it printed so far
  stays in the conversation, under `Error: command stopped by the user after
  4s`. So does a running one's when the session is stopped (`chi sessions stop`).
  A message that waited behind it runs when the session starts again: a terminal
  attached here says so under its closing line (`1 message waits: it runs when
  the session starts again.`), and the web page keeps the message's bubble.
- A `!command` still running at the limit (`execute.timeout_sec`, 120 s) isn't
  killed: it goes on as a background task, what waited for it runs, and the
  model can read that it still runs. Its line then says:

  ```
  Still running at the 120s limit: moved to a background task, not killed.
  task_id: 20261223101500-3f9a2c1d
  chi adds a note here when it ends on its own, while this session runs.
  stdout (so far, tail):
  ```

  Ctrl-C no longer reaches it: `/running` shows it, and `/running stop PID` or
  Stop in chi web's list ends it. With `execute.on_timeout: kill` in the config it is killed at the
  limit instead, and so is one in a `chi -p --non-interactive` run.
- `!commands` and the model's tools run in the session's directory (where it
  was started), whichever terminal you attach from.
- `-p` sends its prompt once attached, `--model` switches the worker's model
  first, and `--no-interrupt` applies to each prompt this terminal sends.
- Prompt history (↑), Tab completion and the idle status line work there.
- If the input line itself fails, one line says why and the prompt comes back empty. If it fails again within 2 s, the
  terminal detaches (exit 1), and the session keeps running.
- The attached view needs reline 0.6.x to draw around the open prompt; with
  another version it prints plainly.

A worker nobody uses exits after `session.idle_exit_minutes` (30 by default, `0`
for never): no turn running or queued, no UI attached (an open web tab or an
attached terminal counts, even an idle one) and no reminder registered. The next
prompt or `--attach` wakes a new worker with the conversation intact; `/stats`
keeps counting from the turns before (they are saved in the session's
`analytics.json`, one record per turn), and the recap is saved with the session.

A session you leave with nothing in it (no prompt sent, no `/model` switch, no
note or image) is deleted as its worker exits, and `/exit` says so; set
`session.keep_empty: true` to keep such sessions. See
[Sessions](sessions.md).

`chi sessions stop ID...` stops each session's worker and waits for it to exit, so
a `chi --resume ID` after it starts a fresh one. A session a schedule runs on gets
one more line per schedule under its stop line, on the same stream, since every
tick skips a stopped session ([The busy check](scheduling.md#the-busy-check)):

    Stopped session 3f9a1c2e-…. chi --resume 3f9a1c2e-… starts a fresh worker.
    Schedule "reflect samagotchi" (ab12cd34) is skipped while it is stopped, and turns itself off after enough skips. Start it yourself: `chi --resume 3f9a1c2e-…`, or a message from a terminal or the web.

A warning, not a question: the stop goes through either way, and a refused stop
says nothing of schedules. With `--remote` the line comes from chi web's
`GET /api/sessions/:id/holds` (read before the stop); a chi web from before it
prints none. A session being continued,
deleted or archived refuses the stop at once, saying so ("session ab12cd34 is
being deleted", "session ab12cd34 is being continued as 7b2d41aa-…: stop that
one"); a short hold (a send) is waited for up to 10 s, then refused ("…; try
again in a moment"). Either way the running turn goes on and that id exits 1. A worker still running an
older chi (from before an upgrade) takes turns, but not commands, or not the
ones newer than it (`/llm-context`, `--llm-context` on `--attach`); the attached
terminal and the Web UI say so, with that restart line.

`chi sessions restart ID...` hands each session to a new worker on the newest
chi installed, without stopping it: an attached terminal and the web's tabs
move to the new worker. It is refused, with the reason, while something would
be lost: a turn running or queued, a question or approval waiting, a `/btw`
still running, an approval relayed from a delegate, or background tasks the
session started. Its reminders move to the new worker with their schedules
(a worker from an older chi still refuses for them). If the worker cannot be
asked (a refused Bridge, protocol mismatch or stuck start), chi sends it TERM
and resumes only when disk shows no running turn, pending question or
approval, queued prompt, or running background task; otherwise it says to run
`chi sessions stop ID`, then send any prompt. That fallback drops reminders,
and may lose a running `/btw` and other in-memory state. A session with no running worker needs no restart (its next
prompt starts one on the newest chi), and an older worker without restart
support needs `chi sessions stop ID`. A stopped session (`chi sessions stop`)
is started again, as `chi --resume ID` does without a terminal: "Started session
ID again on chi X." (or "Starting session ID again; its worker is still
starting."); one being stopped starts once its worker has left, or, if it is
still leaving after 10 s, "is still stopping; restart it again in a moment".
Its delegates the stop stopped stay stopped. Run by an agent (the markers `chi
send` reads: CLAUDECODE, CODEX_THREAD_ID, VIBE_SESSION, AI_AGENT, a chi session's shell) the
restart of a stopped session is refused at once: "can't restart: the session is
stopped; only its owner's message starts it again (on the newest chi); ask your
user to start it: `chi --resume ID`, or a message from a terminal or the web"
(`chi --remote NAME --resume ID` with `--remote`), since only its owner starts a
stopped session. chi web's restart after an update leaves stopped sessions
stopped. The Web UI's `POST /api/sessions/:id/restart` does the same (a body
`{"start_stopped": false}` is an agent's; 409 with `reason` and `detail` when it
can't; `was_stopped: true` in the 200 when it started a stopped session). An attached
terminal says at the join, in one `chi>` line, when the worker or the terminal
runs an older chi than the newest installed (the worker moves with `chi
sessions restart ID`, the terminal with `/detach` and `chi --attach ID`), and
`chi> the session's worker restarted on chi X` when its worker was replaced.

`chi sessions archive ID...` hides sessions from every list (the terminal's,
the web's, `list_sessions`) and keeps them for good: the retention sweep never
deletes an archived session, nor counts it. Its delegates go with it. A live
worker is stopped first; a session running a turn (or with a delegate running
one), one a `--non-interactive` run has, or a `chi scratch` one is refused. `chi sessions
list --archived` shows them too, marked `[archived]` (`archived: true` in
`--format json`); `chi sessions unarchive ID...` brings them back, and so does
a message you send to one (the web, an attached terminal, `chi send`), but not
a delegate's follow-up or a reminder. The web archives from the info bar
(`archive`, before `stop`); the `archived` toggle by the all-sessions search
finds archived sessions. `/archive` in a terminal leaves the session and
archives it (an empty session is discarded instead; `chi scratch` refuses
it). A session whose background tasks (its `task_create` tasks, an `execute`
handed over at its limit, its delegates' too) still run is refused, naming
them (`ab12cd34  refused: background tasks it started are still running: npm
run dev (--stop-tasks stops them first)`, exit 1); `archive --stop-tasks`
stops them first (TERM, then KILL) and says so (`archived (stopped its
worker; stopped 1 background task)`). `/archive` says the same and names
`chi sessions archive --stop-tasks ID`; the web asks in its delete sheet. See
[Sessions](sessions.md#archiving-a-session).

`chi sessions delete [--force] [--chain] [--stop-tasks] [--dry-run] ID...` deletes sessions for good: the
session file and its whole directory (notes, images, queued input). Each id
(or unique prefix) gets one line: `deleted`, or `refused` with the reason.
Deleting a chain's newest link undoes its continue and says so (`… deleted;
the previous link 1a2b3c4d is back in the lists`): the previous link comes
back, not started, with the delegates and notes that had moved on. `--chain`
deletes every link of the session's chain with their delegates (a running
delegate is left running), one line per link and a `chain: …` summary; a
schedule on the chain refuses it. A plain delete takes the session's stopped
delegates with it too (archived ones as well) and says how many (`… deleted;
2 delegates deleted with it; 1 left running: 9d0e1f2a`); a running delegate
keeps running on its own, with its subtree. A delegate that would go and is a
schedule's target, or in a one-turn run, refuses the delete. See
docs/sessions.md (Session chains → Deleting a link). A
session whose worker runs is refused unless `--force` stops the worker first;
one a `--non-interactive` run has is always refused ("in use by a one-turn chi
--non-interactive run or an older chi's terminal; let it finish first"). A
session whose background tasks still run (its own, or a delegate's or link's
the delete takes) is refused, naming them (`refused: background tasks it
started are still running: npm run dev, rspec (--stop-tasks stops them
first)`); `--stop-tasks` stops them first and the line says so (`deleted
(stopped its worker; stopped 2 background tasks)`; one chi can't verify or
read is never signalled: `1 not stopped: task 3f9a2c1d (may still be
running)`). `--stop-tasks` is not `--force`: a live worker is still refused
without it. `/exit --delete` refuses the same way and names `chi sessions
delete --stop-tasks ID`. Exit
status: 0 when all are gone, 1 when any was refused or unknown, 2 on a usage
error.

`--dry-run` prints what the delete would do and deletes nothing: the rows the
web's delete sheet shows (`back`: the previous link an undo brings back;
`goes`: the links and stopped delegates; `stopped first`: its worker or running
turn, the background tasks, another session's with its id in front; `stays`:
the running delegates, and the tasks chi can't verify), each only when it
applies, and which of `--force` / `--stop-tasks` the real delete needs. With `--chain` it prints the chain's choice. `--force` and `--stop-tasks` are ignored in the print-only plan; it reports
which real-delete flags would be needed instead. An unknown id or an id that cannot be resolved exits 1 as a would-be
refusal too. A plan that would be refused prints `would be refused: <why>` instead and exits 1; otherwise it exits 0:

```text
$ chi sessions delete --dry-run ab12cd34
ab12cd34  would delete  "fix the flaky spec"
          goes:          2 stopped delegates (9d0e1f2a, 77aa0b1c)
          stopped first: its worker; 2 background tasks (npm run dev, rspec) — needs --force, --stop-tasks
          stays:         1 running delegate (5c1b22e0), without a parent
```
 The Web UI deletes too: `delete` in the info bar, or the ✕ on a card in
All sessions; it asks first and stops a live worker, and asks again, naming
them, when background tasks still run (OK stops them).

`chi sessions stats ID [--format text|json]` prints a session's cost, tokens
and progress without running a model turn — the same text `/stats` prints in
a terminal, headed by `<id8>  <status>  <model>` (the active alias first,
with its resolved ref in parentheses): a live worker answers its
Bridge's `GET stats`, else the snapshot is rebuilt from the session's saved
`analytics.json` (never starting a worker; a worker that does not answer in
time falls back to the disk and the line says so). `--format json` prints one
object `{session_id, status, live, metrics, settings}` (`settings`: the session's own `--set` values, flat as
`--set` names them, `{}` for none); a session with no
`analytics.json` yet reports `metrics: null` (`(no metrics yet)` in text) and
exits 0. An unknown or ambiguous id exits 1 with `chi sessions stop`'s
wording. See [Sessions](sessions.md#cli).

`chi sessions migrate [--dry-run] [--id ID]... [--json]` moves saved sessions
to the current storage format (`StorageMigration`): today one step,
`session-split-messages` v1, each session's conversation into its own file
beside `<id>.json` ([Messages file](sessions.md#messages-file)). Every session
file, archived ones too, or the ones `--id` names (an id or a unique prefix,
repeatable; one named twice converts once); one a worker holds, one being started or
one a transition holds is skipped (it converts at its own next save), as are one whose
`messages` is not a list and one deleted meanwhile (no folder left), and a run again
converts only what is left. It needs `session.split_messages` on (the default): off, it exits 2 ("split sessions
read as empty in chi 0.201.0 and older: turn on session.split_messages first"),
writing nothing; `--dry-run` reads only and reports either way. The line says
how many were converted (or would be), the session files' size before and
after, how many were done already, skipped (by reason) and failed (each named);
`--json` prints the report. Exit 1 when one failed (its file put back as it
was; when putting it back fails too, the line says so and where its original
is: `<id>.json.premigrate` beside it, to copy back by hand; deleting the
session or pruning it removes the rescue file too), or when an `--id`
names no session (nothing converted). Local only:
`--remote` refuses it.

**One-turn runs.** `chi -p TEXT --non-interactive` (also with `--resume ID`)
runs its turn in this process, with no worker, and holds the session until it
ends. Meanwhile the session is "in use by a one-turn chi --non-interactive
run or an older chi's terminal": `--resume`, `--attach`, `chi send`, `chi note` and the Web UI's sends
refuse it, and the Web UI shows it read-only. `--attach` can't be combined with
`--non-interactive`.

### Muting a memory

`chi --mute NAME` runs a session without a memory: for a memory whose
description mixes the context for a small model, or one a bundle owns
(`gh-helper`, `jira-manager`) that is not worth editing locally. The memory's
file and index line stay as they are; only this session doesn't see it.

- `--memory` and `--mute` are session fields (`preloaded_memory_names`,
  `muted_memory_names` in the session's JSON), written before the worker
  starts. A worker respawned by `--resume`, `--attach` or `chi send` builds
  the same prompt, and a `--resume ID --non-interactive` one-shot keeps the
  lists too (merged with the flags it is given). A fork and a continue keep
  the lists too; a fork drops the reserved `system/delegated` memory, and a
  continuation of a delegate child drops it because the new link is not a delegate.
- A mute wins: `--mute user_preferences` drops that config baseline entry for
  one session, and `--memory x --mute x` is a mute (one warning line).
- Names are checked before the launch, warnings only: `Warning: --memory 'x'
  not found`, `Warning: --mute 'x' matches no memory`, `Warning: 'x' is both
  --memory and --mute; muted`.
- `--attach ID` or `--resume ID` with either flag: the session keeps its
  own, so the flags are ignored with one line,
  `(--mute applies to a new session; <id> keeps its own)`.
- The status row shows `mem: <used and preloaded>` and `muted: <names>`; the
  Web UI's info-bar tooltip shows `memories: … · preloaded: … · muted: …`.
- The `read` tool on `memories/<name>.md` is not refused (a guardrails rule
  can protect the path if wanted).

### Session commands

`/help` lists the commands this session takes, the installed bundles' too, each
with a line on what it does. `/help NAME` (with or without the leading slash)
shows a command's usage and fields; a command without `params:` shows its
`/help` listing line. A typed field error points to `/help NAME`. `/stats`
shows the session's numbers: turns, tool
calls (by tool, with errors), iterations, tokens in/out summed over every
request (with the cached tokens, the cache writes, the re-prefilled tokens and the reasoning tokens when the server
reports them),
the decode speed, generation latency, cancellations, retries (the network's),
thinking cuts (generations a plugin such as loop-guard cut) and output cap hits
(generations that ended at the provider's cap), the thinking blocks a Claude 5.x preserved-thinking recovery dropped
(`thinking dropped:`, only when there were any; [configuration](configuration.md)), context used and window (the used figure is counted against the smaller of the window and the session's LLM context budget, and says so: `context used:     16000 tokens (25.0% of the 64000 budget)`), the memory indexes the session's prompt holds ([Memory](memory.md#the-indexs-size)), the model notes it carried (`model notes:      model_notes_deepseek (system, 612 chars)`, none without any; [Memory](memory.md#model-notes)), the toolkit's prompt text (`kit prompt:       coding (~20 tokens)`, only when its kit has one; [Toolkits](configuration.md#toolkits)), the prompt profile and the model the server says it ran, and the
cost when the provider reports one (OpenRouter's `usage.cost`), and the cost
estimated from a price under `hosts.<name>.models` when it reports none or 0,
marked `~` and naming the current model's host (`cost:             $0.42 reported + ~$0.12 from hosts.gw.models prices (this session only)`;
see "Prices" in [configuration](configuration.md#prices)). The speed line is the last generation's and the session's average
(weighted by tokens): llama.cpp reports it exactly (`87 tok/s out, 1.9k tok/s
prompt (last, server)`); for other servers it is estimated from the first
streamed chunk to the end and marked `~` (`~64 tok/s out (last, estimate)`).
Generations under 8 tokens or 100 ms get no speed of their own, nor does a
reply without server token counts or a non-streamed one. A delegated child
keeps its own numbers: a parent's tokens and cost leave them out.

In chi web a typed `/stats` answers with the same text in a command bubble, at once, beside a running turn too. With no
worker the text is the saved numbers and ends with `(no live worker answered; from the saved analytics.json)`, and no
worker starts. The bubble is a picture of that moment: `/stats` again gives a new one, and a page reload drops it.
Times in it are the chi web machine's. A participant and the start page get no numbers, only a line that says why.

`last cache miss:` says when the model server last read the conversation again instead of using its prompt cache, and
whose doing it was, only when that happened since the session's worker started:
`last cache miss:  12-21 18:57, by chi: tools changed (LLM context layers), 347k tokens read again`, or
`…, by the server after a 21 min pause: chi kept about 120k tokens, 0 were reused`. A new worker's first request with the
same system prompt and tools can't tell the two apart and says so. Earlier ones, and ones from before the worker
started, are in the debug log (`cache_miss`;
[Reading the numbers](internals/prompt-caching.md#reading-the-numbers)).

Side requests have their own line, right after `cost:` (in its place without one), only when the session made any:
`side requests:    3 (recap 2, btw 1) · 14.2k in / 380 out · $0.0012 + ~$0.0009 (not in the totals above)`. It
counts the idle recap (`recap`), `/btw` and every other plugin's `ctx.ask_model` (under the asking bundle's name),
with their tokens and cost: a reported cost as is, else estimated from the price of the model they asked, on its
host (as a turn's, `~`). They are never in the tokens, `models:` or `cost:` lines above it, which stay the turns'.
A recap thrown away (stale, overdue) still counts: it was billed. `chi sessions stats` shows the line too (saved
between turns), and the web's ctx tooltip has the same words.

After a `/model` switch (or a hook's) the tokens line becomes a `models:` block, a row per run of turns on one
model, in order (A → B → A is three rows): the model (`host:model` as asked), when (`10:43–now` while it runs; with
the day when the rows span several), turns, tokens in/out, its average speed and cost. Under the row of the model
switched to, `└ switch prefill 58.0k uncached prompt ≈$0.01` says what its first request prefilled on the new model
(the prompt less the cached reads; `≈` an estimate from the new model's configured price, left out without one). A
`total` row ends the block. The speed line names the model of its last speed, and the cost is from `each model's host
prices`. Past 6 rows the oldest fold into one `N earlier segments` row; a session's turns from before chi recorded
their model are one `earlier turns` row. One model: the output is unchanged. `chi sessions stats` prints the same,
also offline (from the saved records). `/recap` is in
[Session recap](#session-recap), `/model` and `/models` in [Runtime Model
Switch](#runtime-model-switch-assist-mode).

`/llm-context` shows the LLM context strategy, apply rule, budget and cut the next
turn runs under, each with where it came from (`session`, `models: <key>`,
`hosts.<name>`, `llm_context.*`), and the session's own values.
`/llm-context strategy <none|stale|stale,forget> apply <payoff|next_request|turn_end|hard_edge>
budget <tokens|64k|off> cut <window|budget|off>` sets the session's own (any of the four, in one line;
`default` unsets one), and `/llm-context reset` unsets them all. A change is
saved with the session and applies from the next turn's start; the reply says
what it costs: `forget` on or off re-reads the whole prompt once, `stale` turned
on stages the reads already superseded as one batch under the apply rule, and a
layer turned off sends its stubs whole again (turning it back on brings them
back). `cut` says when chi shortens old tool outputs by itself: `/llm-context budget 200k
cut budget` does it each time the context reaches 200,000 tokens; the reply says
when, and it asks nothing. Once the session has a model reply, the two that break the cache now
(`forget` on or off, a layer with applied stubs turned off) ask first and name
the `--yes` line that applies them; `/llm-context reset --yes` works too.
`/llm-context` alone answers mid-turn too; a change sent while a turn runs
waits for the turn's end (see *Typing during a turn*). `/stats` shows
the same values on its `llm context:` line. The web's session bar names the
session's own in its ⚙ chip (`⚙ ctx stale,forget`), whose panel sets them
through `/llm-context … --yes`, one field a tap (its note says what a change costs). See "LLM context: a session's own strategy" in
[configuration.md](configuration.md).

`/working-set` lists the session's working set as the model has it (see [The
working set](#the-working-set)): each file, memory and URL its turns read,
edited or fetched, with its state (`stale`, `forgotten`, `dropped`) and what it
costs as sent, then the changes the next turn starts with. `/working-set drop
KEY…` takes an item out of what the model is sent: every read of it still sent
goes as a stub, `(dropped by the user) — read it again if the task needs it`,
whatever the LLM context strategy (none too), and stays dropped across a
strategy switch. KEY is a path (absolute or the session folder's), `memory:NAME`
or a URL; quote one with spaces (`"my notes/a b.md"`, as the listing shows it). `/working-set undrop KEY…` sends it whole again. A change applies
from the next turn's first request, which also carries one line telling the
model what you dropped or brought back (so it doesn't read it again by reflex);
the reply says what it frees and the tail the server reads again (a drop changes
history, so the prompt cache breaks there once). An undrop before that request
undoes the drop for free. Refused, with why: an item only edited or written
(nothing of it to drop), one not in the set, an older session's output chi
can't name. The model can't undo a drop (`forget_outputs` refuses it). One
`memory_read` of several names is one output: dropping, undropping or pinning
one name acts on that read whole, so on the others too, and the reply names
them (`; the same memory_read holds memory tone: dropped with it`).
`/working-set pin KEY…` keeps an item from the model's `forget_outputs` (the
[forget layer](configuration.md#llm-context-the-forget-layer)): it refuses every
read of it, those to come too, until `/working-set unpin KEY…`. A pin sends
nothing different (no cache break) and is saved with the session, so a respawn,
a continue and a fork keep it, across a strategy switch too; under a strategy
without forget it waits until one has it (the reply says so). The listing marks
it `pinned`, and under forget the next turn's line tells the model. A pinned
item can't be dropped until you unpin it; a pin takes back a drop not yet sent
(free), and asks you to undrop one already sent first.
`/working-set add KEY…` brings an item in: the next turn's line asks the
model to load it before anything else (`read` for a file, `memory_read` for
`memory:NAME`, `web_fetch` for an http(s) URL), so it costs the model one tool
call, and what it reads is an ordinary read (droppable, forgettable, in the
set). Nothing is sent until then, and `/working-set unadd KEY…` takes an add
back for free. On a stale or forgotten item it is a refresh (the model reads
it again). Refused, with why: a file that isn't there (or a directory), a
memory neither scope holds, a URL that isn't http(s), an item the model is
sent whole now, a dropped one (undrop it instead), one already added. The
listing's last line names the pending adds (`added lib/tax.rb`). The model is
asked, not forced: a model may skip the read.
`/working-set` alone answers mid-turn too; `drop`/`undrop`/`pin`/`unpin`/`add`/`unadd`
sent while a turn runs wait for the turn's end.

When a plugin search lists a file, memory or URL, a later `/working-set` row
may end with `found by <tool> <tool_id>`. This is provenance only: it does not
change what the model receives.

`/edits` lists the edits of what the model is sent: what the agent forgot, what you
or a plugin dropped or replaced, and chi's stubs of outdated outputs. One edit is
what one call changed, with one note and an id (`b3f9a`). The head line says how
many are in force, what they free and how much of the conversation the model gets;
then the newest turn's edits (who, what, size, note), one line per older turn (at
most 12 turns), chi's stubs as one line and the edits that wait for a running turn's
end. `/edits turn N` lists one turn's. `/edits restore ID…` sends an edit again,
whole: its id, or any entry it covers. `/edits drop REF… [NOTE]` stops sending
entries: `t41` a tool output, `step:t41` the whole step that made it, `#57:3fa2` any
other entry (an answer, a message: the refs `forget_outputs` lists); the model reads
one line in their place, `(dropped by the user: NOTE)`, and a dropped step leaves
nothing of itself. A quoted word is the note's, never a ref (`/edits drop t9 "t41"`): write refs bare
(`/edits drop "t41"` answers the usage). A change asks nothing first; its answer says what it frees and
what the next turn reads again, as `/working-set drop` does. Refused, with why: what
is dropped already, a ref from an older list (`the conversation changed: list
again`), the system prompt, chi's stub of an outdated output (a newer copy is sent).
chi's own cut is one edit in the list. After its restore the next turn cuts again when the
context is still over the limit: first set `/llm-context cut window` or a larger budget.
`/edits` alone and `/edits turn N` answer mid-turn too; a change sent while a turn
runs waits for the turn's end. A change is yours only (a web tab, a chi TUI, your
own `chi send`): an agent's line is refused (its way in is `forget_outputs`). The
original text stays in the session file and on your page. chi web has the same
as `GET` and `POST /api/sessions/:id/edits` (the list, and a change or a dry run;
[internals/llm-context-edits.md](internals/llm-context-edits.md)).

`/thinking` shows the thinking level the next turn runs at and where it came
from (`session`, `--thinking` / `SAMAGOTCHI_THINKING_LEVEL`, `models: <key>`,
`hosts.<name>`, `thinking.level`). `/thinking off|minimal|low|medium|high|xhigh|max` sets the
session's own level, which comes first; `/thinking default` unsets it. It is
saved with the session (a `--resume`, a continue and `/model` keep it) and
applies from the next turn's start; the reply says what the change costs the
prompt cache: the whole prompt on Gemma 4 (native, or a local chat server whose
model name says gemma: `<|think|>` starts the prompt), only the tail on Qwen
(native, or a local llama.cpp or Splash server), and the whole conversation on a
remote chat host (OpenRouter, a hosted API). `/thinking` alone answers
mid-turn too; a change sent while a turn runs waits for the turn's end, and
skips that turn's warm-up. `/stats` shows the level on its `thinking:` line.
See "Thinking" in [configuration.md](configuration.md).

`/reasoning-history` shows which of its own reasoning a chat host's model gets
back from the next turn on, and where that came from (`session`,
`SAMAGOTCHI_REASONING_HISTORY`, `models: <key>`, `hosts.<name>`, the default
`turn`). `/reasoning-history drop|turn|all` sets the session's own level, which
comes first; `/reasoning-history default` unsets it. It is saved and carried as
`/thinking`'s is, and a native host ignores it (the reply says so). A change to
or from `all` once an earlier reply has thinking rewrites the earlier replies;
`drop` ↔ `turn` costs nothing. Under `turn` a step-limit Continue keeps the
reasoning of the turn it continues. `/stats` shows it on its `reasoning history:`
line, the web in the session bar's ⚙ panel (`⚙ reasoning all` once the session set its own). See "Reasoning history" in
[configuration.md](configuration.md).

`/toolkit` lists the tools the next turn declares (each with its estimated
tokens), the session's toolkit and the tools it leaves out: `reachable
(find_tools): …` (built-ins and plugin tools the model reaches with find_tools and call_tool)
and `removed: …` (only `/toolkit add` brings one back), or `not loaded: …` when
the toolkit removes call_tool, and its kit's prompt text when it has one (`prompt: <first line> (+N lines, ~T
tokens)`). `/toolkit remove TOOL` is hard: a tool the
toolkit left out reachable becomes unreachable (saved, and asked first once the
session has a model reply), also after an add. `/toolkit NAME` puts
the session on another toolkit (dropping its own adds and removes); `/toolkit
add TOOL` and `/toolkit remove TOOL` change one tool (a tool's name keeps its
case). The change is saved at once and applies from the next turn's start; a
running turn keeps its tools. `/toolkit` alone answers mid-turn too; a change
sent while a turn runs waits for the turn's end. The web shows a session that
isn't on `full` as the `tools` chip. See [Toolkits](configuration.md#toolkits).

`/parent-answers` shows what a parent agent may answer on this session's
questions: the level that applies, the session's own and config.yml's
(`parent answers: standard (this session: standard; config.yml
guardrails.parent_answers: soft)`). `/parent-answers hard|standard|soft` sets the
session's own, `/parent-answers default` drops it; it is saved at once and
holds from the next answer. It never goes looser than config.yml's (the reply
says when config.yml's applies instead). Anyone may tighten it; only you loosen
it, at an attached terminal or the web: `chi send`, a piped or marked
attach and `chi -p --non-interactive` are refused. `/parent-answers` alone answers
mid-turn too; a change waits for the turn's end. No chip: its reply is where the
web shows it. See [Guardrails](guardrails.md#answers-from-a-parent-agent).

`/driver` shows the agent that drives this session (`driver: agent claude (its
messages go in as yours: …)` or `driver: none`): an agent's message there is as
yours was (no header line, not counted toward `session.max_wakes`); any other
agent's is a visitor's. `/driver NAME` names one, `/driver none` drops it; saved at
once. Only you name it, at an attached terminal or the web: `chi send` and an
agent are refused. The agent that creates a session (`chi send --new` from Claude
Code) drives it without this; `chi send --new --driver NAME` names one at the start.
See [An agent's messages](sub-agent.md#an-agents-messages-driver-and-visitor).

`/running` lists what this session is doing now: the turn (with the step it is at, or what it waits for), a step that
runs for more than 2 s, your `!` command, the background tasks and the bundles' setups, each with its time. chi web
shows the same list from the status in the session bar, with a Stop. The MCP servers the session has started are under
Services, with no Stop: the next call starts one again ([The mcp bundle](bundles.md#the-mcp-bundle)). It answers at once, also while a turn or a `!`
command runs. The last line counts chi's own threads.

```
  Turn: Run the tests and…         3:12   waits for task npm test
  npm test                         2:48   task, started by the model, pid 48213
  npm run build                    1:05   task, started by the model, pid 48377

  Services
  chrome                     1 h 12 min   service, started by the mcp bundle, pid 47100

  3 other chi threads
```

`/running stop 48377` ends the background task with that pid, the model's or your own moved `!` command, and says
`Stopped: npm run build`. Only a line you type does: an agent's (`chi send` from one) is refused. Ctrl-C stops the turn
and a `!` command, which have no pid in the list.

With no job it says `Nothing is running.`, then the services if there are any. It needs a worker, so `chi -p --non-interactive "/running"` says so.

`/bundle NAME` loads a bundle that is out of this session because config.yml's `bundle.on_demand` lists it, from the
next turn on (`btw@1a2b3c4d is in this session from now on, the installed version: 1 command. From the next turn
on.`). It is `/reload NAME` for such a bundle, with the same checks and the same question before a cache restart (its
apply line is a `/reload` line), and the same senders: you, at an attached terminal or the web. The bundle stays in
the session, after a restart too. `/bundle` alone lists what is out; it answers mid-turn, and a load waits for the
turn's end. While a bundle is out, its command answers how to load it, with text after it too, and nothing goes to
the model; the answer offers the load (a **Load** button on the web, `/bundle NAME` in the terminal's input). See
[Bundles on demand](configuration.md#bundles-on-demand).

`/reload NAME` runs bundle NAME's plugin as it is on disk now, from the next turn on: after `chi bundle upgrade
NAME`, after an edit to a `--dev` bundle, or for a plugin that failed to load when the session started. The answer
names the code hash it ran and the new one (`spikey reloaded: 1a2b3c4d → 9f3e21aa, 1 command, 1 tool, 1 hook`), or
says it already runs what is on disk. When it can't, it says why and the old version keeps running: an error in a
file (with its file and line), today's refusal of an edited normal install (`differs from the installed one
(reinstall the bundle)`) or of a too old chi, a `--dev` folder whose `manifest.yml` names a part the install didn't
link (`chi bundle install --dev PATH` again, then `/reload NAME`), or one marked as a guard (`required: true` or a
fail-closed hook): restart the session. A bundle
installed after the session started comes in the same way: `/reload NAME` loads it (`later@1a2b3c4d is in, the
installed version (installed after this session started): 1 command, 1 hook`), with the same checks, and says what
waits for a restart: its settings and, when no tool or prompt text change rebuilt the prompt, its memories' lines in the prompt's
memory index (`memory_read` reads them at once; its guardrail rules apply without a reload). A trial from a folder of
such a bundle waits for that first load. A plugin from the session's start that was uninstalled since goes out with
`/reload NAME --out` (as a test bundle does, below; bare `/reload` lists it `(uninstalled since; --out takes it
out)`), unless it is a guard or has more than hooks, commands, tools and prompt sections; any other form names `--out`. A folder that is not installed comes in as a test bundle (below). A change to
config.yml's `bundles:` settings needs a restart (the session keeps the ones it read at its start). Typed during a turn it waits for the turn's end: the
turn ends on the old version. A new version that changes a declared tool or a prompt section's text restarts the
prompt cache, so it asks first (below; one question for both: `inline-widgets's version on disk (9f3e21aa) changes its
prompt section picks (1,870 → 1,902 characters).`), naming the version's hash; after it the answer says `Its prompt
text changed (picks: 1,902 characters): the next turn's prompt is rebuilt; the prompt cache restarts once.` (rebuilt: an AGENTS.md or memory
edit made since the last build comes in with it). A code-only edit of a plugin with a section asks nothing and costs
no cache restart. A new section that raises, returns something that is not text or more than 2,000 characters refuses
the version (`probe not reloaded: prompt section teach: RuntimeError: boom; still running 1a2b3c4d`), where a
session's start would leave it out with a warning. The question names the version's hash: `/reload NAME --to 9f3e21aa --yes` applies exactly the bytes it asked
about, even if the files changed since (chi kept them), also after a later question (the answer then adds
`(from an earlier question)`). That is the one line that applies after the question: `/reload NAME --yes` (with or
without a hash) asks as `/reload NAME` does, and a `--yes` with `--from`, `--back`, `--save` or `--list` is refused
(`--yes goes only with --to HASH or --out`), nothing done. Every open terminal and web tab offers the new command list at once. Only you reload, at an
attached terminal or the web: `chi send`, an agent, a schedule and a card's or block's button are refused. A
`chi --remote` terminal can reload too; a `--from` path, `~` and a `--save` DIR are then on the worker's machine. What the reloaded version doesn't
get: `session_start` (a worker's first turn only); its `before_turn` runs at the next turn. A version whose hook
raises is skipped and says so once, as at a start: a reload of cost-cap, work-cap or loop-guard with a broken hook
no longer caps.

Trying a version, and going back (a bundle that is installed, `--dev` or not, with the same first scope):

| You type | The session does |
|---|---|
| `/reload NAME --from PATH` | tries the plugin as it is in the bundle folder PATH (its `manifest.yml` names the files): `spikey@9f3e21aa, a trial from /Users/me/work/spikey; was 1a2b3c4d, the version this worker started on` |
| `/reload NAME --back` | goes back to the good version that ran before this one (one that loaded and whose hooks didn't fail) |
| `/reload NAME --to HASH` | loads a version this worker kept, by the first letters of its hash |
| `/reload NAME` | loads what is installed (for a normal install, back to the original) |
| `/reload NAME [--to HASH] --save DIR` | writes the running version's plugin files (or that kept one's) into the new folder DIR, with a `reload-version.txt` naming the hash; no `manifest.yml`, so it is not a bundle |
| `/reload` | lists the plugins: the version that runs, where it came from, the version on disk when it is another, a failed mark |
| `/reload NAME --list` | lists the versions of NAME this worker kept: hash, running or loaded, failed (with the hook and the error), refused (why), an open question, where it came from, when it last ran |

A test bundle: a bundle folder you (or the agent) made that is not installed comes into this session with the same
forms, and goes out with `--out`:

| You type | The session does |
|---|---|
| `/reload probe --from ~/work/probe` | loads it: `probe@9f3e21aa is in, a test bundle from /Users/me/work/probe: 1 command, 1 tool, 1 hook. /reload probe --out takes it out` |
| the same line after an edit | a new version, as a trial: `probe@77aa01bc, a test bundle from /Users/me/work/probe; was 9f3e21aa, …` |
| `/reload probe --back`, `--to HASH`, `--list`, `--save DIR` | as for a trial |
| `/reload probe --out` | takes it out: `probe is out (was 77aa01bc): its 1 command, 1 tool, 1 hook are gone. /reload probe --back loads it again` |
| `/reload` | lists it after the installed ones: `- probe@77aa01bc, a test bundle from /Users/me/work/probe (not installed)` |

A version that adds or takes away a tool or a prompt section's text asks first, as every reload does (`probe's version
in PATH (9f3e21aa) declares probe_search; adds prompt section teach (412 characters).`): `/reload probe --to 9f3e21aa
--yes` applies coming in, `/reload probe --out --yes` going out. A test bundle is the plugin's code only (its prompt
sections are plugin code, so they load): not its rules, memories, scripts, toolkits or settings (it runs with what config.yml's `bundles: probe:` held when
the session started), and nothing chi web draws from an installed manifest (panels, chip rows, block renderers,
forms); the first answer names the keys its `manifest.yml` has that are not loaded, and says so when its data folder
already exists, and when a bundle by that name stored secrets there (a plugin's data folder and secrets go by the
bundle's name: one named like a bundle installed once reads what that one left). After `--out` the files it wrote stay; `--back` brings it in again. It refuses the names
`core` and `index` (chi's own: no plugin loads under them, installed or not), a name that is installed (that is a
trial), a plugin with more than hooks, commands, tools and prompt sections (`probe can't be loaded on the fly yet (it has services):
install it and start a new session`), a fail-closed hook, a command or tool name somebody else holds, and the names
of chi's stand-ins for the participants bundle (`/share`, `/participants`). `--out` refuses an installed bundle
(`probe is installed: /reload probe loads the installed one` while a test version of it runs, else uninstall it and
restart); a plugin from the session's start that was uninstalled since is not replaced by `--from` (`was uninstalled
after this session started: /reload NAME --out takes its plugin out`), and the answer after a `--back` or `--to` that
lands on such a version names `--out` too. When its worker leaves (a restart, the idle exit, a continue) the test bundle is gone, and
the next worker says once: `probe (a test bundle, 77aa01bc) ran until its worker left; it is not loaded now`. The
agent asks for one with its `plugin_reload` tool (below); `chi self plugins` lists its row, and the note after
each in and out tells it (an out's says `The user took it out.`; each such note ends with the agent's road, `The agent
asks with plugin_reload (from:, back: true, to:, out: true); /reload is the user's.`).

A path is the last thing on the line, as typed (two spaces, a folder named `-y`): flags go before it
(`--to HASH --save DIR`; `--save DIR --to HASH` is refused, nothing made). A path with a newline, a character you
can't see (a direction mark, a line separator) or a space other than a plain one (a no-break space) is refused. `~` is your home folder and a relative
path is taken from the session's working folder. A trial is the plugin's code only: the answer says when the
folder's `manifest.yml` also differs in other keys (rules, scripts, memories, settings), which are not loaded. It
refuses a folder of another bundle, the installed copy itself (`/reload NAME` loads that), a plugin file that is a link, a `requires_chi` this
chi doesn't meet, and `required: true` in the folder's manifest; a file with an error is refused with its file and
line, and the old version keeps running. The first hook failure of a version (or a failure of its prompt section at a
later build: `prompt section NAME (bundle NAME) failed (…)`) adds the ways back, when there are
any: `spikey@9f3e21aa is marked failed: /reload spikey --back loads 1a2b3c4d; /reload spikey loads the installed one`.
The model is told too: once the session has a model reply, a switch puts its answer into the conversation as a context note from `plugins` (with `The user reloaded it. \`chi self plugins\` says what runs now.` and the agent's road after it), and so does that first failure line of a version this worker switched to (with `The user types /reload; the agent asks with plugin_reload.`); a reload that changes nothing, a refusal, a question and a start version's hook failure add nothing. Nothing switches by itself. `--back` skips a version marked failed; `--to` can still load it. A kept version that ran
and is refused because its prompt section fails now is marked failed too, so the next `--back` goes past it. `--save` refuses a DIR
that isn't empty, one whose parent folder doesn't exist, and one inside chi's own folders.

Versions are kept in the worker's memory only (the one it started on, the running one, `--back`'s, and the 20 that
ran or were read most recently keep their files; older ones are listed as dropped, and past 50 such lines, the
oldest are forgotten). After a restart, an idle exit
or a continue, the session runs what is installed and, when the version that ran was another (a trial, or a
`--back` or `--to` to a version that is no longer the installed one), says so once in every terminal and tab that joins (`spikey
ran another version (9f3e21aa) until its worker left; this worker runs the installed one (1a2b3c4d)`), until that
bundle's next switch, and tells the model with the same line as a note from `plugins` before its first turn (once the session has a model reply); `--back` then has nothing to go to. Keep a version longer with `--save`, or in your own folder.
A trial runs code from that folder in this session with your rights and config, as `chi bundle install --dev` and a
new session would: `chi bundle try` is the road with a sandbox and a cost cap. Another session of the same bundle
sees nothing of a trial, and `chi bundle status` reads the disk: in the session, `/reload` is the list that is true,
and `chi self plugins` is the same facts for the agent.

**The agent asks: `plugin_reload`.** The agent has the same forms as a tool: `plugin_reload(bundle: NAME)` (the
installed version), `from: PATH`, `back: true`, `to: HASH` (a version that ran in this worker) and `out: true` (a
test bundle, or a plugin uninstalled since the session started). Each one opens an approval card, with guardrails
off too, that only you answer (rule `plugin-switch`, `Allow once` or `Deny`; a parent's `chi answer`, System 1 and a
session-wide allow can't): `plugin_reload: probe from /Users/me/work/probe`, and a reason with the hash, where it came
from, the files the manifest lists with their sizes, as a hint the files its code names in a literal `require_relative`
(not shown, and a second load keeps their first copy; a plain path only, else "another file", at most 3), what runs now, the name's data folder and stored secrets (names
only) when it has them, and that the code runs inside chi with your rights and may add prompt text. For a bundle that was out of the session, the card also says `It stays in this session, after a restart too.` chi reads and keeps the bytes before
the card and builds nothing; after your Allow the agent hears `approved: probe@9f3e21aa loads when this turn ends`,
and at its turn's end the worker runs `/reload probe --to FULLHASH --yes` (`--out --yes` for an out) from client
`switch:probe` (labelled `plugin switch`), so exactly the bytes the card showed load. The answer shows on that
row; the agent gets it, a failure too, as a context note that ends `The agent asked; the user approved.` and the
agent's road (`The agent asks with plugin_reload …; /reload is the user's.`, never on the row), which starts a short turn
(`chi started this turn because the plugin switch you asked for was done; your user didn't write anything`;
`session.task_wakes`, `session.max_wakes`: [sessions.md](sessions.md)). A Deny keeps the bytes but `back`/`to` by the
agent reach only versions that ran. Stopping the turn, or a turn that fails, drops the waiting switch (`the turn was
stopped: probe@9f3e21aa was not loaded; ask again`), and so does a bundle installed or uninstalled between the tap
and the turn's end (`probe was installed meanwhile: the switch did not run; ask again`). A participant's turn, a
delegate session and a one-turn run refuse the tool, and an agent's `chi send "/reload …"` is refused with the
tool's name. `out` of an installed bundle stays refused (uninstall it). The tool's refusals name its own call
(`plugin_reload(bundle: "probe", from: "PATH")`, `out: true`) and a restart as yours, never a `/reload` line. A `/reload` you type while the turn runs
runs after the agent's switch: yours is the last word.

`/title` shows the session's title (`title: Coordinator`, or without one what names
the session, read from the same `recap.json` the cards read: `title: none (shows the
auto title: …)`, `title: none (shows the recap: …)` when its recap has no title, or
`title: none (shows the first message: …)` with no recap); `/title TEXT` names the session (whitespace collapsed,
cut at 80 characters), `/title --clear` drops the name (anything after `--clear`
is refused with the usage line). It is saved at once,
mid-turn too, and the lists, cards, top bar and tab show it in place of the first
message; a continue's next link keeps it. In the web, `✎` next to the session's
title (its strip card, or the top bar) does it. See [Session titles](sessions.md#session-titles).

<a id="session-objectives"></a>
`/objectives` shows what the session is to achieve, each objective's latest move under it (`last move: …`, recorded by
the model's `objectives` tool; `last move: claims done: …` or `last move: blocked: …` for a move with that state, and under a done move its turn's
runs don't back, `not backed: the last command failed` or `not backed: edited after the last command ran`); [Objectives](sessions.md#objectives) has what that does.
- `/objectives set Two coffees | Stops before checkout (done when: no order is placed)`: a new list. Parts are split by
  ` | ` or by lines; a part may end `(done when: …)`. It replaces the list, and ids go on from the old one's.
- `/objectives add TEXT`: one more (several with ` | `).
- `/objectives edit O1 TEXT`: a new text, the rest of the line whole (it may end `(done when: …)`); id and status stay.
- `/objectives done O1 [O2…]`, `/objectives drop O1 [O2…]`: mark items. An id it doesn't have refuses the whole line, and
  so does `done` on a dropped item. The model is shown a done item as `O1 [done] …` and no dropped one.
- `/objectives undo O1 [O2…]`: back to active, after a mistaken `done` or `drop`.
- `/objectives check O1`: an independent read of O1's latest move, one side request; the verdict comes as a card and as
  `check: …` under the move. Information only: it edits nothing, and it is refused for an objective with no move or a dropped one, and during a participant's turn. See [Objectives](sessions.md#objectives).
- `/objectives track`: the tracker, one side request reading the record for every active objective (at most 8); its
  lines come as a card and as `track: …` under each objective (`(stale)` once the objective changed or the conversation
  moved on), and the listing's first line says `(tracker: running)` while one runs. Information only; refused with no
  active objective and during a participant's turn. `objectives.tracker: on` runs it by itself too. See
  [Objectives](sessions.md#objectives).

All of them run mid-turn too. An edit answers with the new list at once and goes into the conversation between turns.
Refused while a `--non-interactive` run has the session, as `chi note` is.

`/callback ADDRESS` finishes a sign-in a bundle started (`ctx.sign_in`: plan 4's `/mcp login` is the first) when
the browser ran on another device (a phone, a laptop reaching chi web over the network or SSH) and ended on an
`http://127.0.0.1:…` page that doesn't load: copy that page's address and send it here. It runs at once, a turn
running or not, and answers `Got it.` or one line why not (`no sign-in is waiting`, `that isn't this sign-in's
address`). The address holds a one-time code, so chi shows the line as `/callback …` everywhere (the other UIs, the
events, the logs, the shared prompt history); your own terminal's ↑ still has it. A participant can't send it, nor
can a parent agent's `chi answer`.

A `/model`, `/llm-context`, `/thinking`, `/reasoning-history`, `/toolkit` or `/reload` change that restarts the prompt cache
asks first: the reply says the next turn pays it (`The next turn starts without a prompt cache: qwen reads the whole
conversation again (about 41k tokens).`), changes nothing, and names the line
that applies it (`/thinking low --yes`, `/model qwen --default --yes`). `--yes` (or `-y`) applies it at once.
The terminal puts that line in the next input (Enter applies it); the web shows a warning block whose button
(`Switch model`, …) sends it. `chi send ID "/thinking low"`,
and `chi -p "/thinking low" --non-interactive` apply without asking. See "Changes that
restart the prompt cache" in [configuration.md](configuration.md).

### Typing during a turn

The prompt stays open while a turn runs in an attached terminal:

- A line you submit merges into the running turn at its next step (after the
  current tool call or answer): `(goes in at the next step)` at once, then
  `(1 message merged into the running turn)` when it does. It never cuts the
  model's thinking. An answer the model finished just before the merge is printed first.
  A line that comes after the turn's last step runs as the next turn, and so
  does one sent after Ctrl-C: it doesn't merge into the turn being cancelled.
  Reminder turns take merged lines too.
- `/cut TEXT` asks for a cut: a generation that has streamed only thinking for
  `steer.cut_after` seconds (per host/model: `steer_cut_after`) is cut and the
  step starts again with TEXT. The dim
  line says what happened: `(cut in now)`, `(cuts in once the thinking passes
  20 s)` (it waits for the thinking; the step may end first) or `(cutting is
  off; goes in at the next step)` (`steer.cut_after` is 0, per host/model:
  `steer_cut_after`, or no generation to cut).
- `/queue TEXT` runs TEXT as a turn of its own after this one, in an attached
  terminal and the web composer alike: `(queued: runs after this
  turn)` (the web draws it as a queued bubble until its turn starts). It never
  merges into the running turn, and a plain line sent after it still does.
  Several queued lines run one turn each, in the order sent; they still run
  after a Ctrl-C or a failed turn, and a queued line drops a continue offer as
  any prompt does. Other terminals show someone else's queued line with the same
  note. A session whose worker is older than queueing would steer it instead, so
  it is not sent: `(/queue needs a newer worker: restart it with chi sessions
  restart, then send again)` (the web shows the refusal under the line). A line
  with images works the same way: it waits for the turn's end, and the lines
  sent after it still go in at the next step.
  At the open prompt (no turn running) `/cut TEXT` and `/queue TEXT` run TEXT
  as a normal prompt, and the terminal says so: `(nothing is running: sent now)`.
- `/unqueue` (attached terminal) takes back the newest line this terminal
  queued that hasn't started: `removed: <its first 60 characters>`, and its text
  goes back into the input to change and send again (not over typed text: then
  it is in the input history, ↑; not with input from a pipe; its images don't
  come back), then the one before it on the next `/unqueue`. A command typed
  after that text without clearing it (`fix it/unqueue`, `fix it/queue more`)
  runs as the command (the scrollback shows the command alone), and the text stays in the input. `(nothing queued: …)` when none waits,
  `(not removed: it already started)` when its turn won the race, `(not removed:
  it is already gone)` when another client removed it. Other terminals that
  showed it say `(a queued message was removed)`; the web drops its bubble. A
  worker older than it is not asked: `(/unqueue needs a newer worker: …)`. The
  web's composer points at the × on the bubble.
- **The web composer** has a row above the text field in a session (always
  there, so the composer never changes height): the keys while idle, and while
  the turn runs the delivery line (a phone has no such row: while the turn runs
  the line, short, and its `cut in` and `queue` chips take the session bar's
  left, where status, ctx and speed are, while you type or have a choice armed:
  the text field focused or holding text or images, a chip armed or an Apply
  turn held; otherwise the bar keeps them), where a message sent now goes in (`↳ goes in after this
  thinking step · 0:42 · 3k chars`, `… after this tool call (execute · 0:12)`,
  `… after this answer; the turn may go on`, `… once the card above is
  answered`), then two links. With an empty field, no image and no armed choice,
  the desktop row shows only the quiet destination (and a cutting-off reason);
  typed text, an attached image or an armed choice reveals the clock, size,
  cut wait and Enter hint. Focus alone does not reveal them; the links and row stay.
  **Enter** (or Send) is the next step;
  **Alt+Enter** (Option+Enter) or `queue for after the turn` queues it, like
  `/queue TEXT`, and the bubble is dashed (`after this turn`), below the
  running turn's card with the commands queued for its end, until its turn
  starts; its **×** (`Remove from queue`, once the worker acked it) takes it
  back before it runs, in every tab (a toast says why when it can't: it
  already started, it is gone, no live worker), and puts its text back into
  the session's draft when that is empty, to change and send again (a draft
  stays: the text is then in the toast; after a switch to another session
  meanwhile it goes into the left session's empty draft, a toast says
  `Removed: back in <id>'s draft`, else a sticky toast with Copy; images don't
  come back); `cut in now` cuts, like `/cut TEXT` (by click only: it throws the
  thinking away). Cut is enabled only while the step has streamed nothing but
  thinking and cutting is on for the model (the line says `cuts at about 0:25
  if you choose cut in now` until the thinking passes `steer_cut_after`, and
  `cutting is off for <model>` with no cut link when it is 0); the queue link
  is gone for a worker too old to queue (Alt+Enter then sends nothing, keeps the
  text and says to restart the worker). A link clicked with an empty composer
  arms that choice (`cut in now ✓ · Enter sends`); a second click or Esc lets
  go of it. The echo says what it waits for: `waits for the next step` or
  `cutting in…`, then `steered`. A phone shows the short form (`↳ after this
  thinking · 0:42`) with `cut in` and `queue` chips.
- Commands answer, wait or are refused, by what they do:
  - At once, beside the turn: `/stats`, `/recap` (and `/recap on|off|default`), `/help`, `/context` (and
    `/context attach|decline NAME`: a candidate's note still waits for the next turn), a
    plugin's anytime command (`/btw`), and the commands that only show
    something: `/models` (with a filter too), and `/model`, `/llm-context`,
    `/thinking`, `/reasoning-history` and `/guardrails` alone.
  - After the turn: the ones that change something (`/model X`, `/model clear`,
    `/llm-context strategy …`, `/thinking LEVEL`, `/reasoning-history LEVEL`, `/guardrails revoke N`) and
    `!cmd`, whose output
    joins the conversation. `(queued: runs after this turn)` says so at once (the
    web draws the command's bubble dashed, with the same words, until it ran);
    when the turn ends they run in the order sent, a prompt sent before one
    running first and one sent after it running after. A `/model X` sent
    mid-turn doesn't change the running turn, nor a line merged into it later.
    After a canceled or failed turn a waiting `!cmd` is dropped
    (`turn canceled: !ls not run; send it again`): running it would close the
    `!rollback` the turn left; the others still run. A command still waiting
    when the session's worker stops is answered `dropped` too.
  - Refused: `!rollback` (`busy: Ctrl-C the turn first, then !rollback`),
    `/continue`, `/more` and a plugin's command that isn't anytime
    (`busy: wait for the turn to end`). The line goes back into the prompt, so
    Enter runs it once the turn ends.

  A one-word `/word` no command answers (`/modle`) is not steering text either:
  the hint prints and the line is dropped.
- A question (`ask_user_question`, a guardrails approval) turns the prompt into
  a yellow `? ` and lists its choices under it, fitted to the terminal; only a
  line submitted there (but `/continue`, refused then) answers it (a number, `1,3`, a label, `y`/`n` for an
  approval, `; text` for a reason; Enter alone dismisses it), and what you had
  typed comes back once it closes. The choices then go, and one line stays:
  `? Pick a fruit → Banana`.
- Ctrl-C cancels the turn and keeps what you typed.
- Ctrl-D on an empty prompt mid-turn detaches at once and the turn goes on in
  the worker (`/exit` then says the worker stays up: a turn is running).
- `/archive` mid-turn archives once the turn ends: `(archives after this
  turn)`; it also waits for the commands queued behind the turn. While a
  `!command` runs it waits for that one: `(archives after this command)`.

### Images

A model that can see images gets them these ways:

- **`@path` in a prompt** (attached terminal, `-p`): `what's wrong in
  @shot.png?`, `@~/Desktop/a.jpg`, `@"my shot.png"`. Each `@` token that names an
  image file (png, jpeg, gif, webp; bmp, tiff and heic are converted) goes with
  the prompt, and a dim line shows it: `[image shot.png 1280×800 · ~1.3k tokens]`.
  The prompt text stays as typed; an `@` token that isn't an image (a source
  file, a missing path, an email address) is just text. A line with images typed
  while a turn runs waits for the next turn (steering merges text only).
- **A path in plain words**: "check /home/me/shot.png and describe it". The
  model calls `read` on it and sees the picture; the tool line ends in
  `→ image 1280×800`.
- **The Web UI**: paste or drop images into the composer, or pick them with
  its image button (left of Start / Send; on a phone it offers the camera and
  the photo library, and is hidden while a turn runs). Each shows as a chip (× removes it) and is sent with the
  message; an image alone is sent as `[image: name]`. A message takes up to 20
  images of up to 20 MB each; a toast names the files left out (over a cap, or
  not an image). Messages show thumbnails; a click opens one in the
  picture viewer, fitted to the screen: pinch, Ctrl/Cmd + scroll or the bar's − + zoom, a drag or scroll moves, a
  double tap goes close and back, ✕ or Esc closes.
- **`chi send --image PATH`** (repeatable, up to 20) with a message, from a
  script or another terminal: `chi send --image shot.png -m "why is this red?"
  3fa2`. The attached terminal and the web show it like an image typed there.
- **The desktop panel** (macOS, [Desktop](desktop.md#images)): a screenshot on
  the clipboard, an image selected in Finder, or one dropped on the panel goes
  as an attachment with the message.

Images are downscaled to a 1568 px long side (with `sips` on macOS or
ImageMagick; without either, a larger image is refused with a hint) and stored
next to the session in `<session>/images/`, and the session file keeps small
references to them. Each request sends up to the newest 20 images of the
conversation (`image.max_per_request`); past that the oldest are left out ten at
a time (half the limit), so the earlier conversation stays the same between
requests and the server's prompt cache keeps it. A left-out image becomes a line
like `[image shot.png 1280×800 not sent: an older image (chi sends up to the
newest 20)]`.

A model that can't see images (a text-only model, llama.cpp without
`--mmproj`) refuses a turn with images before sending it:
`host main can't take images: …; send text only, or pick a model that can see
images (/model)`, and the typed text (and the web's chips) come back. When chi
can't tell beforehand, the provider's refusal gives the same line. Images already
in the conversation go as placeholder lines after a switch to such a model.
After a provider's refusal chi keeps to text for that model; once the host takes
images, `/model X` (also the model you are on) tries them again.
Settings: `image.*` and `vision:` in [Configuration](configuration.md#images).

### Web Markdown rendering

Web responses are escaped text by default. To render completed assistant
responses as HTML, enable the renderer for the web server (it uses
`commonmarker`, which `bundle install` pulls in from the Gemfile; outside
Bundler, `gem install commonmarker`; a Ruby with no ready-made commonmarker yet
needs Rust, `cargo`, to compile it, and without one the build downloads a
temporary copy):

```sh
chi web --web-markdown
```

`chi bootstrap` offers to turn it on (and install commonmarker) on a terminal
(see [First setup](#first-setup)). The setting also supports `SAMAGOTCHI_WEB_MARKDOWN=true` or the global config:

```yaml
web:
  markdown: true
```

Only finalized assistant messages are rendered; user messages and live streaming
chunks remain escaped text. The stage's asking text (the whole reply that asked
a waiting question or approval) shows raw at once, then as markdown, its links
opening in a new tab; a resolved question card's copy of that reply renders when
the card is first opened (its summary line stays plain). A text the page already shows and renders later goes
through `POST /api/render` (`{text}` → `{html}`, up to 64 KB; `html` is null
with markdown off), the same renderer and sanitizer. Generated HTML is
sanitized, raw HTML in model output is not trusted, and unsafe links are
removed. If Markdown is enabled without
commonmarker installed, Chi Web keeps the normal escaped-text display and shows a
warning explaining how to install the optional gem. While Markdown is off, the
owner's session view shows a one-line tip saying how to turn it on (and, when
commonmarker isn't installed, how to install it; the text is the server's,
`markdown_tip` in the session payloads, never on a participant's page); its ×
hides it for that browser (`chi_markdown_tip_dismissed` in localStorage).

Every prompt and answer has a copy button (on hover; always shown, dimmed, on a
touch screen), and so does each code block of a rendered answer. An answer
copies its Markdown source, not the rendered text; a code block copies just
its code; a prompt copies the text as you typed it. On a phone or a touch
screen a code block's button sits in a strip above its first line, clear of
the code.

A fenced block a bundle draws (```` ```mermaid ```` with chi-mermaid installed) shows as a picture; a click on it
opens the picture viewer. When the bundle reports the diagram's parts (its regions), its nodes can be pointed at in
the viewer: the mouse over a node outlines it, a tap or click selects it and a card above the zoom bar names it (its
label, and its name in the source), a tap on an arrow or its label selects the arrow ("Bridge → Engine · events"), a
tap on empty space clears. On a phone a tap takes the nearest node within a fingertip, unless an arrow or its label is
right under it. Tab reaches the nodes as one stop, the arrow keys go to the nearest node that way, Enter selects, Esc
clears the selection and a second Esc closes. A drag, a pinch and a double tap work as before. A photo, a diagram from
a bundle that reports no regions, or one with over 600 parts: the viewer as before, nothing tappable.

A long answer (over 25 lines or 2,000 characters of its text) can be folded
by hand: a "▾ N lines" row is its top edge once its turn has ended. Click
it and the answer closes to one line in its own box,
"▸ its first line · N lines" (the
first line of what a hook presented in its place, else its first heading,
else its first line); click again to unfold. A delegate report's reply
folds the same way, and so does a long prompt you sent (over the same
threshold; its folded row shows its first line as typed). A delegate
report itself starts folded, a short one too, and so does a peer's answer
(one row: the peer, its verdict, its summary and its length). Folding is this browser's choice, kept per session in
localStorage (`chi_answer_fold:<session id>`, the last 200 folded answers and prompts;
the keys of sessions gone from the list are dropped when the list loads);
other viewers (a participant's browser too) are not affected. A jump into a
folded answer (a claim link, say) unfolds it for that page load.

What nobody says in the conversation folds too: a plugin's or chi's own line
shown on its own (source-links, skills, cost-cap…), a context note that starts
nothing, an objectives line and a plugin's nudge fold into one closed row where
the first of them sits, "▸ 3 notes · claude-inbox, source-links, skills". A tap
(or a click, Enter, Space) opens it and the items show under it as they are;
another closes it. A warning among them marks the row with a yellow edge and
"⚠ 1", and it stays closed. Your prompt, the answer and a note that starts a
turn stay as they are, and a time divider between two items gives each side a
row of its own. The row isn't remembered: a reload or another session shows it
closed again.

Delegate reports and peers' answers next to each other and to those notes are
one line too, a segment per kind: "1 report · Claude: changes · 3 notes ⚠ 1"
("Claude ×2" for two of one peer's answers, "Claude answered" without a
verdict). A tap on a segment shows that kind's rows under the line, one compact
row each ("check-in  50 tool calls, no answer yet", "child ab12cd  The guard is in.  17 lines"), one segment at a
time; a tap on a row opens its text. A report
or a peer's answer alone keeps its own row, notes alone their notes row. What
ends a line: your prompt, chi's answer, a card, a time divider. On a phone it
stays one line, the notes segment cut short first. The line isn't remembered
either: a report or an answer you opened shows open again once you tap its
segment.

**Revise** rewrites an answer and stacks the versions. A finished turn's
final answer has a Revise button on its bottom edge (on hover; always shown
on a touch screen), unless it's a Verify turn's answer, a canceled or failed
turn's partial answer, or an earlier version in a stack. Revise arms the
composer with a chip, "Revising: ‹its first line› ✕"; your next message (say
"cut it shorter") is sent as a Revise of that answer. ✕, emptying the box or
opening another session lets go of it. When the Revise turn completes with an
answer, the earlier version folds where it was into one stub row,
"▸ v1 · “its first line” · 84 lines — superseded by v2": its prompt, its
steps and its answer, all behind it (a warn card, a verdict card and the
recap stay on view). Click the stub to unfold that version in place (kept per
browser, with the folded answers); a time divider between two folded stubs
moves into the later stub. The newest version has a chip, "v3 · 2 earlier ▾",
listing every version by its prompt; pick one to jump to its stub. Before
that chip, a "‹ 3/3 ›" switcher reads an earlier version's answer in the
newest one's place (its left edge dashed while it shows; Copy copies the
version on view, and the chip names it, "v1 of 3"); › back to the newest. Switching only changes what this
page shows, and a reload shows the newest again. Revise
again on the newest version adds to the stack. The model is no longer sent the earlier version's answer (its prompt
and steps still are): chi drops it by itself when the Revise turn completes, says so on the turn's ✂ line with what
the next turn reads again, and lists it under `/edits` as chi's ("revised in turn 8"), where Restore sends both
versions again. Stacks are session data (the
stamp is on the Revise prompt, see [sessions.md](sessions.md), Revise
stacks): every page shows them, live and after a reload, a participant's too.
A participant (`chi share`) gets Revise on the answer to their own message
only, while no one else's turn (the owner's, another participant's, a wake
turn's) came after it; the owner's answers have no button on their page, and
a closed composer shows none. A send that came too late is refused with
"someone else's turn came after this answer: send a new message instead",
the text and the chip kept. A session whose worker predates
Revise (started by an older chi) disables the button and shows the chip as
"Revise: restart this session to use Revise"; a message sent then is a plain
one. A Revise turn that fails comes back into the composer with its chip.

### How the page draws a turn

**The stage** pins the running turn above the composer, in its own
card, so it stays on screen without scrolling: a status row (what it is
doing, the step, the elapsed time), your prompt on one line, the newest
narration sentence (else the newest thinking one, in italics; click it for
the step's reasoning), the running tool with what it does, and the last
three calls. A plugin's or hook's notice and a plugin's nudge ("check-in
nudged the model") show ahead of those calls for about 4 s, as their rows
wait in the closed block. A card that needs you (a question, an approval, check-in)
sits in the stage too. When the model asks its own question after a reply,
the turn moves into the conversation: your prompt, its steps (closed; they
open in place) and the reply that asked, as a bubble labelled `chi · step N
· asking you`, read from its first line; the stage keeps only the card, and
the conversation scrolls freely behind it (the card's `↑ its reason` leads
back to the reply). Answered, the card sits under that reply and the stage
goes back to the running turn. While an approval, a delegate's relayed
question or a hook's question waits, the stage shows the whole text of the
reply that asked it (in place of its newest sentence) above the card, until
you answer. Once answered, the model's
question or its own approval keeps that reply (a delegate's relayed
approval, a hook's question and the step limit don't): two muted lines
under its `question → answer` line, the whole text when you open the card,
live and after a reload (the reply's bubble folds into those two lines when
the turn moves into the history). The chip at the stage's bottom edge, `N steps · M tool
calls` with one tick per call, opens the turn block right above it (newest step first
while it runs; a tick opens its step); once a question moved the turn into the
conversation, the chip and its ticks open the steps there instead, in order. Below the chip, past a dashed rule, wait the
messages queued for after the turn and the commands queued for its end; they go into
the history after the turn's answer. `▾` folds the stage to its status
row, remembered in this browser. The stage keeps its height while a turn
runs: it grows, with a short ease, when a card or the answer needs room and gives the room back
only when the turn moves into the history. When the turn ends the answer shows in
the stage, and the whole turn moves up into the history once you are not
using the stage (the pointer over it, a touch or scroll in the last 4 s,
keyboard focus or a selection keep it) for 1.5 s: the stage slides away
under the composer, then the turn appears in the history. Sending the next
message moves it at once. The history is never scrolled while a turn runs, and only
follows the hand-off if you were at its end. The `/` command list opens
over the stage's lower edge.

**The turn block** shows a turn's work as *one block*: in the stage's cloud
while the turn runs (newest step first), in the history after the hand-off
and on a reload. The running
generation is the live part on top (its thinking, its narration, its
tool rows), the earlier ones below it collapsed to one line each
(their narration's first line, else their first call's title such as
`edit lib/a.rb`, and a call count), expandable for inspection. A tool row
says what the call did: a file's path relative to the session's folder, a
command without its leading `cd … &&` (the full parameters on hover). Under it a done row shows its
output's first 300 characters; an `execute` and a `task_wait` with its log's tail show the last ones (a test
run's summary, a failing exit line), without the success `exit: 0` line; a gate-corrected call's `ran as:` line only on hover; all of it on hover. The live thinking is one line: the
newest complete sentence, changing at most once per 1.5 s. Click it for the
full text; a peek is per step (the next step's thinking starts closed
again). When a step ends its thinking closes to a plain `thinking` line
(unless you opened it); a step that only thought shows that line alone. The
live narration is a box of about three lines that fills sentence by
sentence (a sentence shows once it is complete) and scrolls to the newest
when full. When the turn ends the block closes to its summary (`3 steps
· 8 tool calls · execute ×7 · read ×1`, after the turn's
[footprint](#the-working-set) when it has one). Opened, it shows its outline when any of
its steps said something: one line per step that wrote text (that text's first
line), and each run of steps that only called tools or thought sits behind one
`· N steps` line that shows them. That includes a reply a line was steered into: its
step is a row like any other, and the answer that follows is the bubble. A canceled or failed turn with such a step
stays open, as its last narrated step is the only text you get. A reload draws
the same from what was saved: a failed turn whose stream dropped mid-narration
saved no such step, so it reloads closed. Either way the answer is a normal bubble under the block (Markdown,
annotate). A plain answer
without tools ends exactly as it does today. Rows the code collapses stay
as you toggled them. A reloaded session shows the same block
from the saved messages (each step's thinking, narration, tool parameters
and output, the output capped at 2000 characters) and the timing records
(status and duration per row). On an `api: openai` host the model's
reasoning is saved with each step for this (and sent back to the model
within the turn: see "Reasoning history" in [Configuration](configuration.md));
steps saved before that have none, so they show no thinking. An `edit` or
`write` row has a closed `diff +3 −1` under it that opens to the change it
made (up to 120 lines or 8 KB), live and after a reload (see
[Guardrails](guardrails.md#ask) for the diff an approval shows first).

`web.view`, `chi web --web-view`, `SAMAGOTCHI_WEB_VIEW` and `?view=` were removed with the turn view (the
stage is the only view; a config.yml that still sets `web.view:` warns about an unknown key).

**When things happened**, on the owner's page and on a participant's: where 10 minutes or
more of quiet passed between the end of one activity and the start of the next (a turn, a context
note, a reminder), the history has one dim centred line, `── 14:32 · 47 min later ──`; the date is
added when the day changed or the turn wasn't today (`── Sat 24 Oct 09:10 · 13 h later ──`).
Nothing marks active work: a long turn followed at once by the next has no line. Hovering a prompt,
an answer, a note or a reminder shows its full local time, and the recap's label says when it was
written (`recap · 14:32`). The times are the history entries' `at` (see
[sessions.md](sessions.md)); a session saved before them takes its turns' times from their timing
records, and shows no hover times.

### The working set

The stage view shows what a turn brought into the model's context: the files
it read, edited or wrote, the memories it read or wrote and the URLs it
fetched. It is on by default; `web.working_set: false` (or `chi web
--no-web-working-set`, `SAMAGOTCHI_WEB_WORKING_SET=false`; `?working_set=0` on
the page URL for one page load, `?working_set=1` back on) turns it off, and the
session bar shows the `mem N` chip again.

- **The rail**, on the right of the stage's live slots: the running turn's set
  in four lines, folded as it grows (files under one folder become
  `…/web/public/ · 9 files ✎2`, memories `◆ 3 memories`, else `N files · K
  dirs`), with the newest entries marked for a few seconds and the context
  ring once its fill is known. It never changes the stage's height. Its `–`
  folds it to one line (`SET 17 + ◆ name`), kept per browser; a click opens the
  list. In a stage narrower than 760 px it is one line under the last calls;
  on a phone it isn't shown.
- **The footprint**, each finished turn's block's summary line, live and after
  a reload: `touched …/web/public/ · 4 files · ◆ 2 memories s2–10 · +1 url ·
  edited 1`, then `n stale`, `n forgotten` or `n dropped` while some are (a file
  changed after the turn read it, even at its very end, says so here), with the
  steps' count at the right. A step tag (`s2`) goes to that call's row; the rest
  of its words opens the turn's list; the chevron or the count opens the steps.
  A phone shows the footprint alone, no count. A turn that touched nothing has
  none: its summary is the count.
- **The `set N` chip** in the session bar, in place of the `mem N` chip (whose
  tooltip goes too): the session's whole set, preloaded (`--memory`) and muted
  (`--mute`) memories included; its dot lights when the set changed since you
  last opened it.
- **The list** the three open (a bottom sheet on a phone): always the whole
  session's set, last touched first, files grouped by folder (a group opens in place), memories
  (used, preloaded, muted) and URLs, each with what was done to it (`read ×2`,
  `read, edited`, `preloaded`) and a step tag (`t2·s3`: where it was last touched; `prompt` for a preloaded
  memory) that goes to that call. The order is taken when the list opens and holds while it is open: what chi
  touches meanwhile comes in on top, the other rows stay put. With the session's prompt parts known, "Read in
  this session" comes first, then the conversation's row, then "From the start" (the system prompt's parts),
  folded to one line (with its `held twice` count) until you open it; a fold you set is kept for the session. The header's `session | ‹ turn N ›` is a lens:
  the chip opens the session, a footprint or the rail opens a turn, and `‹` `›`
  step through the turns. In a turn's lens the rows that turn touched are lit,
  with that turn's words and step tag (`s3`), the others dimmed; the line under
  the header says `turn 2 touched 3 · 1 new`; a folded group still shows its lit rows. A file opens
  as its row's title does, a URL in a new tab. A row (on hover or keyboard
  focus) and a folded group offer `drop`, which runs `/working-set drop` (see
  `/working-set` above); a dropped row offers `undrop`, and so does one whose
  drop holds on some reads only (`part dropped` in `/working-set`'s listing:
  an older read stubbed by the stale layer, or a newer read sent). Between turns it
  applies at once; while a turn runs it waits for the turn's end: the row is
  dashed with `drops next turn` and an `undo`, and the list's foot counts the
  pending changes (`undo all`), in every tab and after a reload; the stage's
  rail dashes the item's line too (its tooltip says `drops next turn`). On a phone a
  tap on a row opens its actions under it. `drop` is greyed, with why on
  hover, for an item only edited, a memory only preloaded, or one already
  forgotten. Under a strategy with forget a row also offers `pin`
  (`/working-set pin`, pending as `applies next turn` mid-turn); a pinned row
  shows `📌` and `unpin` (under any strategy), and its `drop` is greyed until
  you unpin it.
  The list's foot (a phone's last row) takes a path, `memory:NAME` or a URL
  and runs `/working-set add`: the item shows as a dashed `+ name` row with
  `reads next turn` and an `undo` until the next turn starts (the model is then
  asked to read it, and it joins the set as the model reads it). A stale or
  forgotten row offers `refresh`, the same add of it. While a turn runs the
  stage's rail shows an add queued for its end as a dashed `+ name · next turn`
  line.
- **What chi has of an item**: a row's `▸` in the list peeks at it (its latest edit's diff, else its newest
  read's first lines, or a memory or a whole `.md` file rendered); `Open the timeline` (also a tool row's
  `timeline` and a file ref's ▾ `What chi has`) puts the item's timeline over the stage, newest first: reads merged
  into line slices over a strip of the file, edits as diffs, what chi no longer has greyed (with `undrop` for your
  drop), a changed memory's `Now · diff`. A memory and a whole read of an `.md` file show as rendered markdown (a
  leading front matter as source above it), with a `rendered | source` switch on the card; a slice of a file stays
  numbered source, and with markdown off everything is source. `← Stage` or Esc goes back to the same place, ↑↓
  step through the set; on a phone it is full screen (`‹ Set`, `‹ ›`). Yours only: a participant's list has no `▸`.

Only `read`, `edit`, `write`, `memory_read`, `memory_write` and `web_fetch`
calls that succeeded count; files an `execute` touched don't.

What the model still has of each item comes from chi, not the page, so it is
the same live, after a reload and in every tab:
- **stale** (faded): the file changed since the model last read, edited or
  wrote it, whatever changed it (a later `execute` such as `sed` or `git
  checkout`, your editor, another session). The model's own successful edit or
  write doesn't make a file stale. Chi checks at each request and when you
  open the list, so a file changed while the session sat idle shows stale on
  opening it. A turn saved before chi kept that record shows its files live.
- **dropped** (struck): you dropped it (`/working-set drop`, the list's
  `drop`); its reads are sent as stubs under every strategy until you undrop
  it.
- **pinned** (`📌`): you pinned it (`/working-set pin`, the list's `pin`);
  `forget_outputs` refuses it.
- **forgotten** (struck): nothing of the item's content is still sent to the
  model under the session's current LLM context strategy (`forget_outputs`
  forgot every read of it; see
  [the forget layer](configuration.md#llm-context-the-forget-layer)). Lines a
  forget kept count as still sent. Under `/llm-context strategy none` nothing
  is cut, so a forgotten item is live again from the next request.

The list says `stale`, `forgotten` or `dropped` in words with each row, and how many
tokens its content costs as sent (`~1.2k`); a folded group shows its forgotten
members as `✂n`, and a footprint adds `n forgotten`.

### Web annotate presets

Selecting text in an answer, a thinking block, a tool row or one of your
messages shows **Annotate** (with a mouse, once you let go of the button),
which quotes the selection into the composer for a note under it. Next to
it sit quick replies, by default `Agreed` and
`Could you please elaborate?`: a click quotes the selection the same way
with that text already written as the note. It only fills the composer,
never sends, so you can collect several quotes and edit before sending.
On a touch screen (a phone, a tablet) the bar sits just above the composer
instead of next to the selection, where the system's own Copy menu and the
selection handles would cover it; several pills wrap to a second row.

Participants get the same on their page (a `chi share` link, the main
page): a selection quotes into their composer with the same
presets; no plugin pills and no Copy link there.

After the presets comes a built-in **Verify**: the quote, then
an ask to check the claim against the code and end on a line `Verdict:
confirmed|refuted|unclear — <reason>`. Verify is offered only on text in a finished turn's final answer, the
claim a verdict card can come from; elsewhere (an earlier reply, a step, a message, a line added mid-turn, a turn
still running) the bar keeps its other actions. A session whose worker predates Verify (started by an older chi) refuses it (409
`verify_unavailable`); a participant's page disables Verify and Verify fresh with a hint to restart the session. On your page a selection in a turn
also offers **Copy link**: a link to that turn and quote for a participant's
browser (the one their invite link was opened in), which opens their page
scrolled to the quote and highlights it; with no one invited, a link to it
on your own page. A secret in the selection goes into the link as
`[redacted]`, as the participant's page shows it. One browser holds one participant link at a time, and
opening a participant's invite link yourself swaps your own sign-in for it
(see [participants.md](internals/participants.md#what-a-participant-sees)).

The list is `web.annotate_presets`, `|`-separated (at most five; a preset
can't contain `|`; a YAML list works too):

```sh
chi web --web-annotate-presets "Yes|No|Why this way?"
chi web --web-annotate-presets ""   # only Annotate
```

```yaml
web:
  annotate_presets: "Agreed|Could you please elaborate?"
```

`SAMAGOTCHI_WEB_ANNOTATE_PRESETS` overrides the file, but an empty value
there means the default, not "none": use `""` in the file or on the command
line. A `chi web` that already runs keeps its list; restart it.

### chi web on your phone

`chi web` listens on 127.0.0.1 only. `--web-host lan` (or `web.host: lan`
in config.yml) also opens it on this machine's private IPv4 address, for a
phone on the same Wi-Fi:

```sh
chi web --web-host lan
```

```
Chi Web on http://127.0.0.1:4567/?dir=/Users/me/projects/app (public: …)
Local: http://127.0.0.1:4567/?dir=/Users/me/projects/app#code=chc_…   ← opens chi web as you once, within 10 minutes (…)
LAN: http://192.168.1.55:4567/?token=…   ← anyone with this link can run commands as you
Plain http: the link and your traffic can be read by anyone on this Wi-Fi.
<the link's QR code>
```

Scan the QR code with the phone's camera. The page trades the token in the
link for a cookie (kept 400 days) and drops it from the address, so a
bookmark or a home-screen icon keeps working across restarts. It opens on
the project chi web starts in (`--start-dir DIR` or `web.start_dir` picks
another; outside a project (no repository or marked folder) it shows every session); the header's `all` shows
every project's. A home-screen
web app on iOS has cookies of its own: if it opens on "needs chi web's
access token", paste the token there (the part of the link after
`token=`), or open the link once in it.

- Every request needs the token (the cookie, or `Authorization: Bearer
  <token>` for curl), this Mac's on 127.0.0.1 too: a participant's pair turn
  runs commands here. Without it the page says how to get in (with a box to
  paste the token) and the API answers 401. On this Mac open the `Local:`
  link (`chi web --open` opens it): its one-time code (10 minutes, once) sets
  the cookie for 127.0.0.1 without the token in the address; the LAN link
  works here too. The cookie for 127.0.0.1 holds a value derived from the
  token, not the token: the browser sends it to a server on any other local
  port too (a dev server that logs headers), and that server can't use it
  from the network (unless something forwards it to this machine's
  loopback), as Bearer, or as the token; `chi web --new-token` ends it. The LAN address's cookie (your phone's, or this Mac's when it opens
  the LAN link) is the token itself. chi's own probe (`GET /api/info` with no token or cookie)
  gets a few fields (version, pid, features, the LAN address, the start
  folder), nothing of the sessions.
- The token lives in `$XDG_STATE_HOME/samagotchi/web-token` (0600).
  `chi web --new-token` replaces it: a running chi web takes the new one at
  once, and every phone has to scan the new QR code.
- A second `chi web` prints the LAN link and QR code again, and a new
  `Local:` link (`--open` opens it). A plain
  `chi web --web-host lan` while a chi web without LAN access runs asks you
  to stop that one first. `chi self` says whether chi web runs on the LAN.
- `lan` picks the first private address (10.x, 172.16–31.x, 192.168.x) on an
  interface that is up, not a VPN tunnel, bridge, VM or container, and names
  the others; `web.host: 10.0.0.3` picks one yourself. An address outside
  those ranges (a Tailscale 100.x one, a public one) works, with a warning.
  After the address changes (a new Wi-Fi), restart chi web. IPv6 isn't
  offered.
- It is plain http: the token and everything you do travel unencrypted on
  the Wi-Fi. Use it on your home network, never on a shared one (a café, an
  office guest network), and run `chi web --new-token` if a link leaks.
- On http the browser has no notifications: the bell is hidden on the phone,
  and the tab title still counts what needs you.
- Off the home Wi-Fi: `chi web --tunnel tailscale` gives chi web an https
  name on your tailnet (Tailscale Serve) for its run and prints its link's QR
  code; see [Tailscale Serve](configuration.md#tailscale-serve-your-tailnet).
- Notifications on the phone, also while chi web isn't open there: on the tunnel's https link, Add to Home Screen,
  open the Chi app, tap its bell and turn on **This device**; approvals, questions and failed turns then push to the
  phone. The same sheet lists the other devices (a long-turns-done switch each, Remove), and `chi web push ls|rm|test`
  does it from the Mac (see [Phone notifications](configuration.md#phone-notifications-web-push)).

#### The session bar

The session bar is one row at every window width, with no swiping and no second line. What doesn't fit folds into ⋯ by
priority, the least needed first: the folder and the 🧰 toolkit, then model notes, the working set (or memories),
participants and delegates, the model, the chain links, stop session, the speed, ⚙ (first down to its icon), continue →
and the id. The status, ctx and ⋯ always stay. On a phone (600 px or less) the row is the status, ctx, the speed, ⚙ (its
icon, a dot when the session set its own) and ⋯.

⋯ opens a popover (a bottom sheet on a phone) with what the row folded away:

- a row for each folded chip, each opening what its chip opens: the id (a tap copies it), the model and the 🧰 toolkit (a
  tap shows the full text a tooltip gives elsewhere), ⚙, the working set (or the memories with `web.working_set` off),
  participants, chain links, the parent, delegates, model notes and an older worker's Restart;
- one line with the folded ones of the speed, the clock and the folder;
- Archive (or Unarchive) and Delete always, Continue and Stop when folded, under the same rules and confirmations as the
  buttons on the row.

On a wider screen ⋯ shows how many things it holds. A dot on ⋯ says something folded behind it needs a look: the accent when
the working set changed or a participant is here, the warning colour when a delegate waits or the worker runs an older chi.
The attached context's chips keep their own second line under the row.

### Remote sessions

(For a phone or a script that only needs to send a message and read its answer over HTTP, without chi on that side,
see [Thin clients](thin-clients.md).)

The session commands also reach another machine's sessions, through its chi
web on the LAN: the sessions, workers, memories and code stay there. On the
other machine (the Studio), run `chi web --web-host lan`; on this one (the
laptop), add it once with its token (the part of its LAN link after
`token=`, or its `$XDG_STATE_HOME/samagotchi/web-token` file):

```sh
chi remote add studio http://192.168.1.29:4567 --token-file studio-token
# studio  http://192.168.1.29:4567  chi 0.103.0, LAN 192.168.1.29
chi --remote studio send --new --dir /Users/me/projects/app --wait -m "fix the flaky spec"
chi --remote studio answer ab12 --question q1 --option 1
CHI_REMOTE=studio chi peer say claude ab12 --wake --summary "validate x: VERDICT OK" --wait 8 < answer.txt
```

- `chi remote add NAME URL` checks the address and token first (`GET
  /api/info`) and says what it found: the chi it runs and its LAN address, or
  why not: nothing answers (start chi web there with `web.host: lan`), the
  token was refused, or a hostname (chi web answers its LAN IP only: use the
  IP, which changes with the Wi-Fi), or a chi too old for remote sessions.
  Nothing is saved then. The remotes live in
  `$XDG_CONFIG_HOME/samagotchi/remotes.yml` (0600), their tokens inside: a
  token runs commands as you there. `chi remote ls` (`--format json`) never
  prints one; `chi remote add` of an existing name replaces it.
- `--remote NAME` goes before the command (`chi --remote studio note …`),
  `CHI_REMOTE=NAME` in the environment does the same for every command a
  script runs; the flag beats the variable, and there is no default remote.
  An unknown name exits 2.
- What runs there: `send` (every form: `--new`, `--wait`, `--queue`,
  `--cut`, `--image`, a session command), `answer`, `note`, a session's
  `context add|push|ls|show|rm`, `sessions
  list|stop|restart|archive|unarchive|delete` and `mcp serve` (an MCP host
  on this machine driving that one's sessions). The rest runs on this machine
  only and exits 2 with `chi <command> runs on this machine only: run it on
  <remote>`: `context refresh|mute|unmute` and `--project`, `sessions
  stats|prune|clean`, `broadcast` and the machine's own commands (`bundle`,
  `memory`, `update`, …). `chi remote`, `--version` and `--help` always run
  here.
- `send --new` needs `--dir`, that machine's absolute path (no folder of this
  one is guessed); `--toolkit`, `--set` and `--parent-answers` are checked
  against that machine's config and bundles. `sessions list` lists every
  project's sessions there (`--scope=project --cwd DIR` one project's), each
  on the same line a list here prints. `context` takes the session ids (no default session),
  and a URL resolves through that machine's bundles.
- A participant token can send `--image` too: each file uploads to that grant's
  participant image route before the turn is sent.
- That machine's config.yml decides what it checks for `send` and `answer`:
  a parent agent's `/more yes` and options (`guardrails.parent_answers`),
  a loosening `/parent-answers`, images to a model that can't see them. Each
  target refuses its own (`ab12  refused: …`), where this machine refuses
  before sending to any.
- `send` to a session that was continued asks that machine for its chain's
  newest link first (`GET /api/sessions/resolve?id=X&head=1`, `{id, asked,
  via}`) and sends there. An older chi web ignores `head=1` and answers
  `{id}`: the message goes to the id named, as before. A participant's token
  never asks (their grant is for one session).
- Waits run on the server, 30 s at a time, until the answer or your own
  `--timeout`; exit codes are the same. The commands chi prints for what to
  do next work as pasted: they carry `--remote NAME` (`chi --remote studio
  answer ab12 --question q1 --option N`, `chi --remote studio send --wait …`),
  under `CHI_REMOTE` too, an attach as well (`chi --remote studio --attach
  ab12 shows it`, `sessions stop`'s `chi --remote studio --resume ab12`).
- `sessions delete|archive --stop-tasks` needs a chi web there that lists the
  `stop_tasks` feature (`GET /api/info`); an older one is refused before
  anything is sent (update and restart chi web there), and without the flag
  an older one deletes or archives as it always did. A new chi web answers an
  older CLI's delete or archive of a session whose tasks run with 409
  `tasks_running`, which that CLI prints as a failure.
- `sessions delete --dry-run` needs a chi web there that lists the
  `delete_plan_all` feature; an older one is refused before anything is asked
  (update and restart chi web there), since its plan would leave out a plain
  session's delegates.
- A remote that can't be reached names itself and why (`chi send: remote
  studio (http://192.168.1.29:4567): connection refused`, exit 1; with
  `--format json` an `error` object).
- Plain http, the same as the phone's: use it on your home network.
- The macOS desktop helper's panel lists and sends to a remote's sessions too: see
  [Desktop helper: Remote sessions](desktop.md#remote-sessions).

A session there in this terminal (the attached TUI, through that machine's
chi web; its worker stays there):

```sh
chi --remote studio --attach ab12                      # attach (wakes its worker if it exited)
chi --remote studio --resume ab12 -p "go on"           # resume there, run one turn, stay attached
chi --remote studio --dir /Users/me/app -p "hi"        # a new session there (--dir required), one turn, stay
```

- The same TUI and exit codes (0 detached, 3 a question left waiting with
  input from a pipe, 1 otherwise), every printed command with `--remote
  studio`. Prompts, session commands, `/model`, `!cmd` (a shell command **on
  that machine**, under its guardrails), `/queue`, `/cut`, `/unqueue`,
  `/detach`, `/exit`, `/exit --delete`, `/archive`, `/continue`, `/stats` and `/recap` work
  as here, on that machine's session (`/exit --delete` deletes it there).
  The status row's children segment counts its delegates there, and a join
  shows the steps' durations and a failed or canceled turn's line from its saved records
  there. A chi web too old for one of them says so in one line ("remote
  studio runs chi X, too old for this command through --remote: update chi
  there").
- A new session needs `--dir`, that machine's absolute path; `--model`,
  `--thinking`, `--llm-context*`, `--toolkit`, `--tool`, `--no-tool`, `--set`
  and `--parent-answers` are checked there (exit 2 for a bad one). With
  `--attach`/`--resume` they work as here (`--model`, `--thinking`,
  `--llm-context*` change the session; the others are named as ignored).
  `--non-interactive` (use `chi --remote studio send --new --dir D -m TEXT
  --wait`), `--verbose`, `--memory`, `--mute` and
  `--append-system-prompt` run on this machine only (exit 2).
- `@path` images are this machine's files (read and downscaled here, then
  uploaded); Tab completes `/` commands and `@path`, not memory names. The
  prompt history (↑) and `no_interrupt` / `no_default_input` are this
  terminal's.
- When chi web can't be reached the TUI says "(lost the connection to
  studio; reconnecting…)" and tries for about a minute, then "(reconnected)";
  what it missed is replayed or resynced. A prompt typed meanwhile is usually
  accepted there and runs when a worker reads it. A worker that went away
  (not stopped) is woken again. The end is worded by why: "The session was
  stopped on studio. Resume it with: chi --remote studio --resume ab12", the
  token refused, chi web unreachable, the worker gone, the session deleted.
- The version line names both machines: the worker older than what studio
  has installed (`chi --remote studio sessions restart ab12`), this terminal
  older than studio (`chi update` here).

#### Through an SSH tunnel

When that machine's chi web is only reachable over SSH — behind a sign-in proxy
(`chi --remote` through one isn't supported yet), or bound to 127.0.0.1 —
forward its port and add it as a remote like any other:

```sh
ssh -N -L 14567:127.0.0.1:4567 studio          # the host's web.port, 4567 by default
chi remote add work http://127.0.0.1:14567 --token-file work-token
# work-token: the host's $XDG_STATE_HOME/samagotchi/web-token
chi --remote work sessions list
```

- Pick a local port other than 14567 when this machine runs its own chi web.
- Forward only chi web's port, never a worker's: a session's Bridge answers
  only chi's own clients on its machine (they read its secret from the
  session's folder), so a forwarded worker port is of no use.
- A chi web there with `web.host: lan` or `web.public_url` asks every
  request for the token, one through the tunnel too (`chi remote add` without
  `--token-file` says so), and `chi --remote` sends it as Bearer. One on
  127.0.0.1 only takes a request through the tunnel as local, with no token,
  so any process here reaching the forwarded port acts as you there.
- `-L` binds 127.0.0.1 unless you write `-g` or `0.0.0.0:`: don't.
- Attaching works through the tunnel too (`chi --remote work --attach ab12`),
  plain http, no proxy.

SSH can forward a Unix socket as well, which is how claude-peer's pairing makes
a Claude session on this laptop reachable from chi on that machine
(`pair --inbox-socket <path>`): see [bundles.md](bundles.md#the-claude-peer-bundle), "chi on another
machine".

How it works inside (`SessionAccess`, chi web's routes, where each check runs):
[internals/remote-sessions.md](internals/remote-sessions.md).

### Participants

A session's owner can invite **participants** into it through chi web on the LAN (`web.host: lan`), each with a
link of their own that reaches that one session, whose turns act in it under the owner's guardrails. Sharing needs
the **participants bundle** (`chi bundle install participants`; [bundles.md](bundles.md#the-participants-bundle)),
which no profile installs:

```sh
chi bundle install participants   # once per machine
chi share 3f9a1c2e --name Alex
# p_7c01d2aa  Alex (participant) · session 3f9a1c2e · expires 2026-10-30 14:02 · cap $2.00
# http://192.168.1.29:4567/?token=chp_…#s=3f9a1c2e-…
# (shown once: chi keeps only its digest; chi share revoke 3f9a1c2e p_7c01d2aa ends it)
chi share ls                    # every session's participants (--format json; never a token)
chi share cap 3f9a1c2e p_7c01d2aa 5   # Alex's turns may cost you $5, from their next one
chi share revoke 3f9a1c2e       # every link to that session; add a participant id for one
chi share revoke --all          # every link to every session
```

- Without the participants bundle, `chi share ID --name …` and the panel's Invite refuse ("Sharing needs the
  participants bundle: chi bundle install participants", exit 1). A link you issued before still opens while it lasts:
  no live conversation (at most their last view of it) and no turns, but the session's title, status and working-set
  file names still show; revoke it to end that. `chi share ls`, `cap` and `revoke` still work; `ls` adds that line
  when it lists an active link. A session already running when you install the bundle
  serves participants after `chi sessions restart ID`.
- `chi share ID --name NAME` starts the session when it is not running, as other session actions do (`--remote`
  too, through that chi web), after every refusal above. A link never waits on it: a start not up in 10 seconds
  says so in one line on stderr, and a session its terminal runs (`chi scratch`, a one-turn `chi -p
  --non-interactive`) is left as it is.
- The link is printed once (with a QR code at a terminal): chi keeps only a digest of its token. Send it to the
  participant; opening it sets their browser's cookie, as the owner's LAN link does. The same link works from the
  command line: its token as `Authorization: Bearer` (a script, another agent, your own second tool; `chi --remote`
  with that token), on the LAN, this machine or an SSH tunnel, not behind a sign-in proxy.
- It works for 7 days (`--expires Nh` or `Nd`, 1 hour to 30 days; `web.participants.expires`), until it is revoked,
  or until the session is archived or deleted. A revoked link shows "This link was revoked by the session's
  owner.", an expired one "This link expired: ask the session's owner for a new one." Every link an older chi issued
  (before role `participant`: its read-only review links and its pair links alike) has ended too: "This link is from
  an older chi — ask the owner for a new link." (the panel lists it as "ended (older link)"); invite them again.
- `chi share` while the session is being continued names the new session to invite in ("session 3f9a1c2e is being
  continued as 7b2d41aa-…: invite there in a moment" while the continue runs; "was continued as …: invite there"
  for a session continued earlier, named whatever holds it, a delete or a stop too); while another change holds it
  and nothing continues it, try again in a moment.
- **Their turns (experimental).** A participant sends messages through chi web's `POST …/turn`: each message is a
  turn of its own, queued behind the running one, that **acts** in the session with its tools, writes included,
  under your guardrails: what your rules allow runs, what they ask about comes to you as "Sam's turn asks: approve
  tool call?" with **Allow once** only (nothing session-wide or repo-wide is approved from their calls), of your stored
  approvals only those for this session ("Allow … for the session") answer their asks (a call you allowed in this repo
  or for a rule asks you again), and System 1 never answers for you. A write outside the project always asks you, whatever you approved before. It can't read or
  write secrets or chi's own files (keys, shell startup files, histories, credential files; by a file tool, a
  command, a glob or a variable), run chi, leave a command running in the background, read the environment or the
  keychain, sweep your home with find/tar/cp/grep, delegate, set or cancel reminders, send notes, start or stop
  background tasks, load tools, forget outputs or write memories, and it asks its questions in its reply, not on a
  card. Its commands run without your secret-named environment variables (`KEY`, `TOKEN`, `SECRET`, `PASS`,
  `CREDENTIAL`, `AUTH` in the name) and are killed at the execute limit rather than left running; a command that
  writes outside the project asks you, as a write does (the tmp dirs aside). A line starting `!` or `/` is refused.
  `chi share` and the panel's Invite warn you with what their turns may do and how many tool outputs the history
  holds. This is an accident guard for a trusted team, not containment: a turn can still send what it reads out
  through `web_fetch` or your MCP tools. A link without `--identity` gets the same access: share it only with people
  you'd let type in your session.
- **Images, queue and cap.** A participant can attach images to their own messages (paste, drop or the image button;
  png, jpeg, gif or webp), up to 40 per invite and within their cap, when the session's model takes images; they see
  only their own images, anyone else's as "N images". One running and 3 waiting turns per participant
  (`web.participants.queue`). You pay: each participant has a spending cap (`--cap DOLLARS`, default $2,
  `web.participants.cap`), counted from their turns' cost and the side requests they cause; a turn stops mid-turn
  once their cap is passed or their link ends, their next one is refused and you get a notice, and `chi share cap`
  raises it. `/stats` shows each participant's spend. Their turns go only to a worker that runs them under your rules,
  and nobody is invited to a session whose worker predates that ("restart the session first"): restart an older one.
  While your turn waits at the step limit (Continue or Stop), their turns wait too (still queued, still counted):
  they run, in order, once you continue, stop or send a turn of your own. Their messages carry a `pair` badge; one
  an older chi ran read-only reads `· read-only`.
- **Their page is the main page.** Their link opens the page you use, as theirs: the session's title, their name
  ("Alex · invited") and when the link ends, the conversation with the same folded steps, answers and live turn box
  (what chi says, which tools and files it touches, the working set's file names; never thinking, tool arguments or
  output), and the composer. Your messages read "owner" to them. Under the composer: the turn's status, the context's
  fill, the speed (the turn's time while one runs) and what they spent of the cap you set ("$0.42 of $2.00 used").
  While their own turn runs they can **Stop turn**, and a message goes in at its next step (Alt+Enter keeps it for
  after the turn); while yours or another participant's runs, it goes in as their own turn afterwards. When their
  turn waits for you (an approval, a question, your Continue) they see that it waits and for what kind of thing,
  never its content. ↑ in their composer recalls their own earlier messages in that session (as the conversation
  shows them; never yours or another participant's). At their cap, in a stopped session, or once their link ended the composer gives way to one line
  and the conversation stays readable. They get none of your controls: no new session, list, rename, model, images
  (yet), session menu, participants panel, cards or approvals, and no file panel (they ask chi to quote what they
  need). They never see tool output or arguments, thinking, approvals or questions, memories, context notes,
  plugin and delegate input, cards, command output, your cost or host paths; secret-shaped text (API keys, tokens,
  private keys) is redacted too. From the command line an invite link
  waits on its turns' replies through the API, or with chi: its link's token in a remote, `chi --remote NAME send --wait -m "…" ID`,
  or `send -m`, which prints the turn id `--wait --turn T` takes; that wait exits 3 with `waiting_for_owner` while
  their turn waits on you (a question, an approval, your step-limit Continue) and 1 with `refused` (`cancel_reason`
  `revoked` or `cap_reached`) when their queued turn is refused before it runs. They can't reach anything else: every other route answers them 403, another
  session 404.
- **Your side of it.** In the session bar, the participants chip (`participants · invite` while nobody has a link,
  then `2 participants`, with a green dot while one is on their page) opens the panel: each participant's state, last visit,
  spend against their cap, turns and expiry, with **Cap** and **Revoke** (revoking ends their page and stream and
  drops their queued turns). **Invite** takes a name, the expiry and a cap, and shows the link
  once, with Copy, Share (a phone's share sheet) and its QR code. A participant's prompt
  shows their name in their colour, live and after a reload.
- `chi --remote studio share …` invites on studio: the link names studio's LAN address. Locally, the link names
  this machine's running chi web, on the port it listens on (it records it in `$XDG_STATE_HOME/samagotchi/web.json`;
  `web.port` when none answers there); without one on the LAN, chi says the link opens on this machine only (as
  the participant there too: a participant's link never opens as the owner). With `web.public_url` the link is
  `https://<public url>/#code=…`; with `chi web --tunnel tailscale` too (its `ts.net` name, which web.json records
  while that chi web answers on its port: a chi web on another port takes web.json over, and the link falls back to
  127.0.0.1). A tunnel link opens only on a device on your tailnet; the grant still decides.
- **A link for one account.** Behind an auth proxy that names the signed-in user (`web.public_url` with
  `web.proxy.identity_header`, or `chi web --tunnel tailscale`), `--identity EMAIL` binds the link to that account:
  it opens only through the proxy, signed in as EMAIL. A forwarded link opened by anyone else says "This link
  is for another account …", and its one-time code still works for EMAIL. `chi share` says `· bound to EMAIL`, `chi
  share ls` `alex@corp · bound`, and the panel's Invite has an email field there. Without such a proxy `--identity`
  is refused (the link could never open); with one, an unbound invite gets a warning line. Through `chi --remote`
  it needs that chi web to have bound links (this version or newer), else it is refused before anything is issued.
  See [configuration.md](configuration.md#inviting-colleagues).
- The owner's own token and the `chi web --new-token` rotation are separate: rotating it ends no participant's link.
- **In the attached terminal.** A participant's message reads `Alex ▸ invited> is step 3 right?`, the name in that
  participant's own colour (queued, running, and the last exchange when you join); yours stay as they were. A line
  says when someone is invited, revoked or their link expires (`participants> Alex joined (p_7c01d2aa)`,
  `participants> Alex left: their link was revoked`), within a few seconds and between turns, and the status row
  counts who is in the session (`2 participants`). From there, on the attached session, the participants bundle's
  commands: `/share NAME [--expires 3d] [--cap 2] [--identity EMAIL]` (the list with the link whole on its own line
  and, on a TTY, its QR code: once, in this terminal only), `/participants` (the list: a row per participant, each
  row's Cap and Revoke as the line to type), `/participants revoke [P]` (one participant, or everyone) and
  `/participants cap P DOLLARS` (the list
  again). They are private commands: the worker runs them at once, beside a running turn too, and answers only the
  terminal that asked; no event, log or session file holds the link. Under `chi --remote NAME` they go through that
  machine's chi web. Every join and leave prints its `participants>` line, yours too.
- **Without the participants bundle** (or with one older than this chi), `/share` and `/participants` answer
  "needs the participants bundle of this chi: run chi update, then restart the session (or chi bundle install
  participants)" in the terminal that typed them, in any case (`/Share`), and are never a model turn; Tab and `/help`
  don't show them. chi web refuses either one sent as a message, as do `chi send -m "/share …"` and the ask route,
  before anything is written. A worker started by an older chi answers `unknown command` with the
  restart hint.

- **A session an older chi started as a review** (`chi review`, the web's Start review) is an ordinary session
  now: it stays in the list, its participants' turns act as anyone's, and it carries its last answer and objectives
  on a continue. `chi review` is gone.

How it works inside (grants, the gate, the routes, the audit trail):
[internals/participants.md](internals/participants.md).

## Runtime Model Switch (Assist Mode)

In interactive assist mode, you can switch the request model without restarting:

- `/model <name>`: set a session-scoped model override.
- `/model host:model` or `/model host:alias`: qualified host routing (only `:` names a host; `openai/gpt-4o` is a model id). `host:alias` applies the alias; an alias whose target names another host is refused (`alias 'tiny' names host 'box', not 'openrouter'`). Aliases apply once: an alias pointing to another alias sends that name as written.
- `/model --default <name>`: set session model and persist as new default (`default.model`) in `config.yml` for future sessions (supports `host:model` full ref). It writes only the file: an exported `SAMAGOTCHI_DEFAULT_MODEL` (or `--model`) still wins over it.
- `/model <name> --alias <alias>`: create alias for current effective model (alias value may be bare or `host:model`).
- `/model`: show the effective model (and default when diverged: `runtime model: <effective> (default: <default>, profile=<name>, <source>)`, e.g. `profile=qwen36, server (chat_template)`). When the session uses an alias, it is shown first with the resolved ref in parentheses; a served model still shows `→ <id>`. When the session's prompt carries model notes the line ends with `; notes: model_notes_deepseek (system, 612 chars)`; a switch's `runtime model set to …` names the new model's ([Memory](memory.md#model-notes)).
- `/model main:served`: follow whatever host `main` serves now (configuration.md, "The model a host serves now"); a bare `/model` then shows `runtime model: main:served → <id>`, the id it runs on now. If the session uses an alias for that ref, the alias leads and the ref remains in parentheses.
- `/model clear` (or `default`/`none`/`off`): clear the session override, reverting to the configured default.
- Once the session has a model reply, a switch to another model asks first from a web tab or a TUI (the new model
  has no cache of the conversation): the reply names the line with `--yes` that applies it, flags and all
  (`/model qwen --alias q --yes`); `--yes` (or `-y`) applies at once. A typo (an unknown host, a bad alias) is an
  error before any question. See "Changes that restart the prompt cache" in [configuration.md](configuration.md).
- A switch also asks before applying a session-owned thinking or context-budget change, even in a fresh session; Continue and non-interactive switches apply it. Each applied change is one line in the conversation (`model> your budget 200K becomes 128K, …`), not in the reply; `chi -p "/model X" --non-interactive` prints those lines on stderr too. A host that starts serving another model by itself (`main:served`) changes no setting: a line says what the new model limits. Creates (`chi scratch` and a plugin's fork too) compute those effects only for a nonblank model you name that isn't the parent session's, and session-owned thinking/LLM-context values; a create keeps the level you give rather than clearing it for an alias's own thinking, and omitted or blank models (including default-model aliases) do not probe or change it. Saved create notices print as `chi send: notice: LINE`; unconfirmed lines retain the existing `chi send: warning: …` fallback. With `--wait`, notices, warnings, the id line and diagnostics stay on stderr while stdout remains only the answer or one JSON object.
- After a provider refused images, `/model X` to that model, also the one you are on, tries them again: with images in the conversation it asks first and says so in one line ([Images](#images)).
- A switch that changed the model (by its resolved ref) in a session with a model reply leaves a line where it
  happened: `model: gemma-4 → qwen-3.5 · Dec 3, 09:31` (the names as the info bar shows them: an alias as typed,
  else `host:id`; the worker's clock). The web draws it as a quiet divider in the conversation, kept after a reload
  and on an archived link; the attached terminal prints `model> gemma-4 → qwen-3.5 · Dec 3, 09:31` (again when it
  joins, if no turn came since). The model never reads it, and a participant never sees it. Every way a switch
  comes in leaves it: typed, picked in the web, `--default`, `--alias`, `clear`, `chi send -m "/model x"`, a
  schedule's `/model` line, and `chi --model X --attach` / `--resume` (sent as `/model X --yes`). A switch before the
  first model reply (a fresh chain link) leaves none: the link simply starts on that model.
- In the web, the info bar's model name is a button (its small chevron) while the session may switch: a click opens
  the start page's searchable model list above the composer, the session's model chosen; a pick sends `/model
  <name>` as typed (its question is the warning block; **Switch model** applies it, and then only the line above
  shows, no command lines). The bar shows the alias first and keeps the resolved ref in its tooltip. On a phone, ⋯'s
  **Model** row opens it. While a turn runs, in a session a terminal owns,
  on an archived or continued link, and for a participant, the name is plain text (`/model` typed mid-turn still
  waits for the turn's end).
- `/guardrails`: the guardrail rules (by source), what failed to load, your stored approvals, and System 1's
  recent auto-allows; `/guardrails revoke N` removes approval N and `/guardrails wrong [N]` flags an auto-allow
  this session should have been asked about (see [Guardrails](guardrails.md)).
- `/models`: list model ids aggregated across all `hosts:` (an alias shows next to its id: a bare alias on every host listing the id, a `host:model` one only under its host; grouped `host (host:port):` with per-host `unreachable` warnings, e.g. an unset `api_key_env`; lists cached 60s, 10 minutes for a remote host; lazy — no startup prefill). Ids the host declares under `hosts.<name>.models` come first, as `rr/x (config)`, and don't count toward the cap; an unreachable host keeps them, under its warning, as `rr/x (config, host down)`. At most 20 ids per host, then `… and N more`; `/models <text>` lists every id containing `<text>` (any case), e.g. `/models qwen` on OpenRouter. A host whose own listing names exactly one id starts with `served → <id>` (with its aliases, e.g. `(alias: splash)` for `splash: main:served`), the name `host:served` takes; an alias of `host:served` is never listed as an orphan.

Notes:

- The switch updates the request `model` field, routes to the matching host (`HostRegistry#resolve`), and resolves the prompt profile again (config, the server's chat template, the name; see "Prompt profile" in configuration.md).
- The ctx % follows the switch at once: the last turn's count against the new model's window (the web's info bar, the attached TUI's status row, a client that joins later), recounted at the next generation. When the new window can't be resolved the web shows `ctx ?` and the attached TUI's status row drops its ctx until then ([context telemetry](internals/context-telemetry.md)).
- After a switch `/stats` (and the web's ctx tooltip) splits the session's tokens, cost and speed per model, with what each switch prefilled on the new model: the `models:` block ([Session commands](#session-commands)).
- Without `--default` the command is session-scoped and does not rewrite config files.
- With `--default` the new default is written to `~/.config/samagotchi/config.yml` (honoring `XDG_CONFIG_HOME`) and takes effect for all new sessions; the current session's effective model is also updated immediately. Bare aliases and `host:model` are both valid.
- `--default` and `--alias` change only their one key's line in `config.yml` (`default.model`, or the alias under `model_aliases:`): comments and the rest of the file stay as written, a symlinked file is written through and keeps its mode. When the edited text wouldn't read back as the expected settings (a flow-style section, anchors), chi writes the whole file out from the parsed data instead, which drops its comments.
- A worker reads `hosts:` from config.yml when it starts (not from the chi that started it). A `/model` that names a host config.yml has now and the worker doesn't (added since) takes it in; a host whose config changed, or a key that is only in a new environment variable, needs a restart.
- The idle recap uses the session's current model (a switch counts from the next recap), unless `recap: {host_ref, model}` pins one.

## Session recap

A short recap of the session, for when you come back to it: what you were
working on, what came of it and what is still open, not a turn-by-turn log.

- It is written once the session has sat idle for `recap.inactivity` (180 s)
  after at least `recap.min_user_turns` (2) prompts, and as a worker exits, when something new was said since the last one. Each one
  builds on the previous recap, so it only sends what is new.
- It is saved with the session (`<session>/recap.json`) and shown as a dim
  `recap>` block when you attach or `--resume`, noting how many turns came
  after it (`recap (before the last 2 turns)>`). One written while you sit at
  the prompt prints there.
- `/recap` shows the saved one and asks for a new one when the chat moved on
  (`writing a recap…`, then the recap when it comes). The web answers the bare
  `/recap` with a note (the recap shows there by itself).
- `/recap off` and `/recap on` turn the recap off or on for this session, at
  once and in any UI (the web composer too, and mid-turn); `/recap default`
  goes back to config.yml's. The reply says both: `recap: off (this session;
  config.yml: on)`. It is the session's own `recap.enabled`, as `--set
  recap.enabled=false` gives it (see [Per-session
  settings](configuration.md#per-session-settings)): saved with the session,
  so a respawned worker keeps it, and it beats config.yml (`/recap on` under
  `recap: false` turns it on here). With it off, `/recap` says so.
- One written while a continue offer waits (the last turn ran out of steps)
  says that turn stopped before the task was finished. Answering `no` counts
  as activity, so the next recap no longer says so.
- It is 2-4 sentences; `recap.sentences` sets another length (`3`, `5-7`,
  up to 10; `--recap-sentences`, `SAMAGOTCHI_RECAP_SENTENCES`). A change
  shows from the next recap written, and updates keep to it.
- It uses the session's own model unless `recap:` names one;
  `recap: false` turns it off. See configuration.md.

## Time gaps (terminal)

The attached terminal shows when things happened without a time on every
line:

- A dim divider marks a quiet gap of 10 minutes or more, before what comes
  next: `── 14:32 · 47 min later ──`, the date added when the day changed
  (`── Sat 24 Oct 09:10 · 13 h later ──`). The gap runs from the end of the
  last activity (a turn's end, a reminder, a context note, a recap) to the
  start of the next (a prompt, yours above its line or another UI's, a
  reminder turn, a note, a recap), so nothing is marked during a turn or
  between turns run back to back. A command (`/stats`, `!cmd`) is no
  activity.
- Attaching to a session whose last activity was 10 minutes ago or more
  says when, after the join block: `── last activity 14:32 · 47 min ago ──`
  (from the newest timed message, else the saved recap's time).
- A recap names the local time it was written: `recap 14:32>`, `recap 14:32
  (before the last 2 turns)>`.
- Only live activity and the join: the terminal doesn't replay the history, so
  older gaps aren't marked. `--non-interactive` prints none.

## Tool Activity Log

Samagotchi now prints a concise, human-friendly tool activity log in normal
chat output. Each tool call is summarized as:

`tool> <action> (<tool> <param-preview>): <status>`

Examples:

- `tool> reading file (read path="README.md"): ok`
- `tool> running command (execute command="bundle exec rspec spec/..." ): error`

Parameter previews are normalized to one line and truncated to keep output concise.

This is separate from verbose mode:

- Default output shows short activity status lines only.
- `-v/--verbose` shows the session's debug records (raw LLM responses and full
  tool call/result payloads among them): dim, above the prompt, in the
  attached terminal; on stderr with `--non-interactive`. See
  [Debug Log File](configuration.md#debug-log-file).

## Persistent Prompt History

Assist mode keeps a persistent prompt history across restarts, one for every
chi prompt: the attached terminal and the `chi web` composer (↑/↓ there)
share it.

- Default history file: `$XDG_STATE_HOME/samagotchi/history.json`
- XDG fallback when unset: `~/.local/state/samagotchi/history.json`
- Optional override: `history.file` in the config, or
  `SAMAGOTCHI_HISTORY_FILE=/custom/path/history.json`
- Stored entries: most recent `100` prompts (and `!commands`; not `/commands`
  or `!rollback`)
- Format: JSON array of prompt strings, mode 0600. Each write holds
  `<file>.lock` and replaces the file whole, so a TUI and the web writing at
  once keep both lines (a symlinked history file becomes a regular file).

Behavior details:

- Prompt history is loaded on startup before the first `>` prompt.
- A running attached TUI picks up the lines other chi processes (the
  web, another terminal) added: before each `>` prompt and on the first ↑ at
  an open one (Ctrl-P, vi `k` too), when the file changed, its new lines join
  the ↑ list after the ones already there, without a
  restart. A `/command` you typed stays under ↑ too. `chi scratch` keeps its
  own list and writes nothing.
- The web records a prompt once its session's worker took it (a refused or
  timed-out send isn't saved), a `!command` likewise; an image-only message
  isn't saved. `chi send`, `delegate` and plugin turns aren't typed at a
  prompt and aren't saved. With `chi web --web-host lan` the list is served to
  token holders (`GET /api/history`), as the sessions are.
- Only real user prompts are persisted.
- Continue-flow inputs (`yes`, `no`, `no, <reason>`, `/more`) are not persisted as prompts.
- In assist mode, pressing `Tab` on an `@`-prefixed token (for example `@lib/sama`) completes project file and directory paths while preserving the `@` prefix.
- Press `Tab` twice to cycle/show multiple matching candidates, similar to IRB completion behavior.
- History read/write errors are ignored so the session continues uninterrupted.

## Status Line

The attached terminal shows one status row under the prompt, drawn when what it says
changes:

```
status> Coordinator | model=Qwen3.6-35B | ↳ 3f2a1c9e | ctx=12.3% (under20) | mem: notes, cli_usage | muted: gh-helper
status> model=Qwen3.6-35B | ⑂ 2 running · 1 waiting | 2 participants | ctx=8.1% (under20) | mem: skill_coordinator
```

- The session's title first, when it has one (`/title`; not the first message a session without one is named by),
  cut to 32 characters and to a third of a narrow row. It follows `/title` from any client (this terminal, another
  one, the web's `✎`, `chi send`) without a restart: the worker's `command_ran` for it carries the new title.
- `model=`: the model in use, `(default: …)` beside it when it isn't the config's default, and
  `model=<served> (served; asked <name>)` when the server said it served another model (not for one its host's
  `hosts.<name>.models.<id>.served` names; see [configuration](configuration.md#models-a-host-serves-but-doesnt-list)).
- `↳ <id>`: the session that delegated this one.
- `⑂ …`: this session's delegate children (forks aren't counted): how many run and how many wait
  for an answer; only the counts there are, nothing when none does (`/children` has the rest:
  done, failed, whether a reply was reported). The terminal reads them from the children's files
  (the delegates in the session's `delegates.json`) when it joins, when a turn
  ends and when a delegate's report merges into a turn. A
  child that starts waiting on an approval (which doesn't wake the parent) shows at the next of
  those.
- `N participants`: who is in the session now ([Participants](#participants)).
- `ctx=`: the kernel's context estimate and its bucket, updated during a turn (on hosts that
  report none, `api: openai`, at the turn's end).
- `mem:`: the memories the session read, with its `--memory` list; `muted:` its `--mute` list.
  Up to 8 names each, then `+N`.
- While a turn runs it ends in `· typing goes in at the next step (/cut, /queue)`; the hint is the first thing dropped
  on a narrow terminal.
- The row is cut to the terminal's width. Without a live region (output or input not a terminal,
  `TERM=dumb`) it prints as a line when it changes.
- `SAMAGOTCHI_STATUS_LINE` / `status.line` (default `on`): `off`, `false` or `0` hides it.

## Tool Tally

A long, tool-heavy turn says what it has been doing. From the turn's 3rd tool call,
a dim row under the activity row tallies its calls, with no model call:

```
12 tool calls (2 failed) · execute ×7 · read ×3 · edit ×2 · last: execute command=bundle exec rspec
```

It lists the top 3 tools by count (ties go to the tool used first), the failed calls
(a call a guardrail or an approval blocked counts as a call, not as failed) and the last
call with its parameters, cut to the terminal width. It starts over with each turn.

- The terminal: the second row of the activity slot, shown while the slot is (the
  model generating or a tool running). Joining a turn mid-way seeds it from the turn so far.
- The web: the activity panel's summary reads `activity · 12 tool calls (2 failed) · execute ×7 · …`
  (without `last:`: the rows show it).

## Activity Row

While a turn runs, one row above the prompt says what it is doing, the spinner frame first
(in the attached terminal):

- `| thinking…` while the model starts, then `| thinking · <sentence>`: the newest complete
  sentence of its thinking, or of its answer (`writing ·`), like the web's thinking ticker: the
  same sentence rules (a list number such as `118.` is no sentence end; a newline is one), and the
  row changes at most once every 1.5 s so it doesn't flicker. A long sentence is cut with `…`, and
  inline markdown is left out.
- `| waiting for the first token… 5s` after 2 s with nothing streamed.
- `| running execute…` while a tool runs (its `tool>` line prints when it ends).
- `| ↻ retrying (ECONNREFUSED) in 0.5s, 1/3` while a failed request is asked again: why (the HTTP status such as
  `503`, the error such as `ECONNREFUSED`, or `stream dropped`), the wait, and the retry of all there will be.
  The web's timing line words it the same.
- `| mcp: starting servers…` while a plugin's slow setup (an init task) runs, between turns too;
  `mcp> ✓ …` prints when it is done.

The spinner turns with time, so a turn that gets no chunks still looks alive. Without a live
region (output or input not a terminal, `TERM=dumb`) there is no activity row; the turn's lines
still print as they end.

## Thinking-Phase Cancellation

While a turn runs, you can cancel it without exiting the process:

- Press `Ctrl-C` to cancel the active request.

Behavior notes:

- Cancellation returns control to the prompt immediately; what you typed there stays.
- The turn ends with one line, `■ turn canceled (Ctrl-C) · 3.1s` (`■`, a stop someone chose, in amber), and for a prompt turn a dim
  `partial progress kept; !rollback restores the pre-turn state` under it (a canceled continue is back where it
  started). A failed turn ends with `✕ turn failed: <summary> · 2.0s` and a dim `prompt restored for retry` when it
  failed before it got anywhere, or on a context overflow (the conversation goes back to before it; the restored note names the files and tasks its lost steps left behind); one that got to
  tool steps keeps them, as a cancel does, with the dim `partial progress kept; !rollback restores the pre-turn state`
  (the model reads a note saying how many steps ran and why it stopped; `chi send --wait` and a delegating parent
  read `the turn failed after N tool steps: <why>; its work so far stays`). The
  attached terminal says the same; the web ends a failed turn whose steps stayed with `✕ turn failed: <summary>;
  partial progress kept (!rollback restores the pre-turn state)`, after a reload too, and says `■ canceled (Ctrl-C)`
  (`stopped` for its Stop button, `by a hook` for a hook's). A turn a bundle's plugin stopped names it: `■ turn stopped by loop-guard` (the web:
  `■ stopped by loop-guard`).
- Visible text the canceled request had streamed stays in the conversation, marked `[interrupted]`, so the next
  message (or a continue) picks up from the half-finished reply; the canceled request's thinking and any unfinished
  tool call are dropped.

## Iteration Limit Behavior

- A turn's step limit (model ↔ tool rounds) is `turn.max_iterations` in config.yml (env
  `SAMAGOTCHI_TURN_MAX_ITERATIONS`, default `300`, an integer of 1 or more). `--no-interrupt` and
  `--non-interactive` turns get the larger of 1000 and it. Reminder turns follow it too.
- Tool side effects that already ran before the limit are not rolled back.
- `Samagotchi::KernelLoop#run` returns a resumable result object with the visible output plus the accumulated
  conversation. If the limit is reached while tool calls are still pending, the result is marked resumable so callers
  can continue from the saved conversation instead of restarting from scratch. The session's `last_turn` records it
  (`"exhausted": true, "limit": N`).
- In a session's worker (plain `chi`, the web, `chi send`) the offer waits as a question between turns, the
  **step-limit question** (kind `continue`, header "Step limit", options Continue / Stop): the session reads
  `waiting` in the lists, the web shows a card with Continue and Stop and a reason box (a reason goes with Stop), the
  session card's badge reads `out of steps` and the bell rings ("hit its step limit"). `chi send --wait` exits 3 with
  it and `chi answer --option Continue|Stop` answers it (see [chi as a sub-agent](sub-agent.md)). It can't be
  dismissed. A new message instead (or a due reminder) drops it and the partial turn stays; a typed `/more …`
  (`/more`, `/more no`, `/more no, <reason>`) answers it too. The word was `/continue` until 0.230, which now goes on in
  a new session; while the question waits, and for a bare `/continue yes` or `no` at any time, it only says to type `/more`. If the worker exits (a stop, a crash), the offer goes with it.
- In the attached terminal (`chi --attach`) the question's prompt reads the continue words: Enter alone, `yes`, `y`
  or `/more` continue; `no` stops; `no, <reason>` stops and tells the model why; `1` and `2` pick the options.
- Continue goes on with the same turn: the model keeps the reasoning (thinking) of the run it continues, on chat and
  native hosts, so a local server's prompt cache stays warm. Continue's text is a steer: on a chat host the reasoning
  starts again from it. See "Reasoning history" in [configuration.md](configuration.md).
- Stop keeps the interrupted turn's work in the conversation, as a Ctrl-C or a new prompt does, with a note for the
  model that it wasn't continued (or your reason); `!rollback` still erases it.
- `--non-interactive` (`chi -p`) has nobody to ask: the turn ends there. A `chi send --wait` on a session nobody can
  answer (an older worker) reports `limit` (exit 1) with how to continue it: `chi send ID -m '/more yes'`
  (not under `guardrails.parent_answers: hard`, config.yml's or the session's own: a parent agent's `/more yes`, sent with `chi send` or typed into a
  piped `chi --attach`, is held to it as `chi answer --option Continue` is, and refused there).
- After `chi bundle install check-in` (it is in no profile), the check-in bundle is off unless its
  `bundles: check-in:` section turns it on ([docs/bundles.md](bundles.md#the-check-in-bundle)). When enabled, its card closes as the turn ends, before the
  step-limit question opens, so the two never stand together; with `after: 50` and the limit of 300 a long turn shows
  check-in cards (at 50, 100, …) well before it.
