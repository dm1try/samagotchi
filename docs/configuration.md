# Configuration

## Global Config File

Chi reads its settings from three places; the first that sets a value wins:

1. a CLI flag (`--server-port 8081`),
2. an environment variable (`SAMAGOTCHI_SERVER_PORT=8081`),
3. the global config file (`server: {port: 8081}`),

then the built-in default. [All settings](#all-settings) lists them.

`chi bootstrap HOST[:PORT]` writes a first config for a model server (llama.cpp, OpenAI-compatible or Anthropic
Messages), or adds it to this file as a `hosts:` entry (see [First setup](cli.md#first-setup)).

Default path:

- `$XDG_CONFIG_HOME/samagotchi/config.yml`
- Fallback when `XDG_CONFIG_HOME` is unset: `~/.config/samagotchi/config.yml`

Example (every section is optional except `default.model`; README.md has a
minimal one):

```yaml
default:
  model: Qwen3-14B-Instruct
thinking:
  level: default        # off | minimal | low | medium | high | xhigh | max | default; see "Thinking"

# The model servers: aggregated /models and per-model routing.
# A bare default.model uses the default host; host:model pins to a host.
# api: openai is any OpenAI-compatible server, llama.cpp's llama-server
# included; api: anthropic is Anthropic's Messages API.
hosts:
  main:
    host: localhost
    port: 8080
    api: openai
  small-box:
    host: 192.0.2.20
    port: 8080
    api: openai

# Idle recap: on by default, written with the session's own model and host
# (on a paid remote host that is one small request per idle window).
# host_ref + model pin another model: host_ref asks that host's OpenAI API (its
# url:, else http://host:port/v1) with its api_key_env; base_url is an OpenAI API
# base as given (e.g. http://h:8081/v1). model is a model ref like any other: an
# alias is applied, and its host:/the alias's host picks the host when host_ref
# is left out; a model naming no host goes where a bare --model goes (the
# default host). A model naming another host than host_ref turns recap off with
# a warning. recap: false turns it off. Each recap also names the session with
# a short auto title (shown when it has no /title), in the same request.
recap:
  # host_ref: small-box
  # model: your-small-model-id
  # inactivity: 180
  # timeout: 30
  # min_user_turns: 2
  # sentences: 2-4   # or 3, 5-7; 1-10 (from the next recap written)

model_aliases:
  small: your-small-model-id
  tiny: small-box:your-small-model-id  # alias may be bare or host:model (hybrid)

# A session runs in a background worker; chi attaches to it, and the web UI
# shares it.
session:
  # idle_exit_minutes: 30   # an unused worker exits after this (0 = never)
  # project_env: mise      # a worker's tools get its folder's `mise env` (off: the starter's env)
  # keep_empty: false       # true keeps sessions nothing happened in (default: deleted when left)
  # max_children: 4         # running sessions one session may have delegated at a time (the delegate tool)
  # delegate_reports: wake  # a child's reply reaches its parent by itself: wake (an idle parent runs a turn), queue, off
  # task_wakes: wake        # a background task finishing unseen: wake (an idle session runs a turn), queue, off
  # max_wakes: 10           # wake turns in a row (delegate reports, finished tasks, context, peers) with no human input

# Baseline memories preloaded into the system prompt (same shape as --memory);
# name entries you have, or chi warns at each start.
# CLI --memory entries are appended after these, deduped.
memories:
  # - system/user_preferences
  # - project/feature-env-template

# Files whose text goes into the system prompt after AGENTS.md (same as
# --append-system-prompt, which adds to these). A relative entry is looked up
# in the directory chi runs in; a missing one is skipped.
append_system_prompt:
  # - CLAUDE.md
  # - ~/notes/house-rules.md
```

Behavior:

- The file is optional.
- Top level is a YAML mapping of sections (`default:`, `server:`, `recap:`, …)
  and the maps described below. Keys are lower `snake_case`, one level per
  dot: `server.read_timeout` is `server: {read_timeout: 600}`.
- Each key takes its own type: a number, a boolean (`true`/`false`, and
  `yes`/`on`/`1`, `no`/`off`/`0`), text, or one of the words the setting
  allows (`auto`, `audit`, `on`, …). YAML 1.1 reads an unquoted `on`, `off`,
  `yes` or `no` as a boolean, so for a setting whose values are `on` and
  `off` an unquoted `off` is the same as `"off"` (`guardrails.system_one.mode: off`,
  `session.task_wakes: off`).
- A key chi doesn't read warns at start, with the closest known key:
  `config: unknown key 'default.modle' (did you mean 'default.model'?)`.
  Names you choose under the maps below (host names, model ids) don't warn.
- Environment variables and CLI flags win over config-file values. A model's
  own settings (`models:`, `hosts:`) layer in between: see
  [Where a model setting comes from](#where-a-model-setting-comes-from).
- An edit to the file needs no restart of `chi web`. A new worker reads the
  file when it starts; a running worker sees only settings whose readers check
  the file again (see [When a change applies](#when-a-change-applies)). The web
  model picker refreshes `hosts:` when the file changes, but a running worker
  keeps its host registry until it is restarted. A worker gets the CLI flags of
  the chi that started it through its environment.
- While the file doesn't parse (or can't be read), a running worker and `chi
  web` go on with the last good settings and read it again when it changes.
  A process that starts with such a file has none of its settings, and says so.
- chi never writes into a file that doesn't parse: `/model X --default`,
  `--alias` and `chi bootstrap` leave it as it is and name the line to fix.
- A newly started worker reads `hosts:` from the file, so a delegate (or any
  session started later) sees a host added after its parent started. Hosts
  come only from config.yml: no environment variable sets them.

This lets you run `chi` without repeating common defaults such as model
and llama host/port on every invocation.

Besides the settings sections, the file holds maps that are read by their
own subsystems: `hosts:` (below), `models:` (see "Prompt profile" and
"Images"), `model_aliases:`, `hooks:` (see [Hooks](hooks.md)),
`guardrails:` (see [Guardrails](guardrails.md)), `bundles:` (a bundle's
settings for its hooks, see [Hooks: Settings](hooks.md#settings); a session's own
`--set BUNDLE.KEY=VALUE`, for a key the bundle's manifest lists in `session_settings:`, lays over them, see
[Per-session settings](plugins.md#per-session-settings); a name no installed bundle has, a key its manifest's `settings:` rules out, or a bundle this chi is too old for (its `requires_chi`), warns at the start of the first session to find it and again only when the findings change or come back (a digest of the lines shown is stamped in `$XDG_STATE_HOME/samagotchi/bundles_warned`; the log has them from every session); `--set KEY=VALUE` does the same for a few core keys,
see "Per-session settings" below),
`bundle:` (which bundles a new session starts without, see [Bundles on demand](#bundles-on-demand)),
`memories:` and `append_system_prompt:` (see "Appended prompt files"). Their entry names (host names, model ids, aliases) are yours to
choose. The `memories:` list is the persistent baseline for preloaded memory entries —
the same name shape as `--memory` (bare name or `scope/name`), merged under
any per-run `--memory` values (config baseline first, deduped). A per-run
`--mute NAME` removes an entry from the merged list for that session (see
"Muting a memory" in cli.md).

## When a change applies

The config reader checks the file's modification time and size whenever a
setting is read. That makes a changed value available to a live reader; it
does not reload every object that already holds a snapshot. "Worker start"
includes a worker respawn. A running turn keeps the settings it already
resolved. chi tells you when a changed setting applies only after a worker
or `chi web` restart.

| Key | Applies | Note |
|---|---|---|
| `default.model` | New session | Existing sessions keep their saved model; change one with `/model`. |
| `default.input`, `no_default_input`, `no_interrupt` | Next CLI run | These set up that run's first prompt or turn limit. |
| `default.max_tokens`, `max_tool_output_chars`, `memory.read_max_chars`, `read.*`, `execute.*` except `execute.description`, `image.*`, `tools.call_tool_declared` | Next matching request or tool use | An operation already in progress keeps its resolved limits. |
| `server.host`, `server.port`, `hosts.*` | Worker start | Includes host addresses, APIs, declared models and host-level settings. Commands (`chi self`, `chi models`, the session lists) and chi web (its model picker, the session cards) read `hosts:` as it is now; a running worker keeps the hosts it started with until it restarts, except that a `/model` naming a host added to config.yml since takes that host in (a changed host, or a key only a new environment variable has, still needs the restart). |
| `server.open_timeout`, `server.read_timeout`, `server.first_token_timeout`, `server.stream_idle_timeout` | Worker start | The worker's clients retain the timeouts set when they were built. |
| `model_aliases` | Next model lookup | A session keeps its resolved model unless it is explicitly switched. |
| `models.<key>.profile` | Session start or `/model` | It is resolved when that model is selected; editing it does not switch the current model's profile by itself. |
| Other `models.<key>.*` settings | Next turn or model lookup | Sampling, thinking, vision, context, window, price and steer settings are resolved from the file for their next use. |
| `thinking.level` | Next turn start | A session's own `/thinking` level is saved in that session and takes precedence; a running turn keeps its level. |
| `turn.max_iterations` | Next turn start | The configured step limit is resolved when each turn begins. |
| `cache.*` | Next request or turn-end warm-up | Cache key and TTL are read for a request; warm-up is checked after a turn. |
| `retry.max`, `retry.base_delay`, `retry.max_delay` | Worker start | The client's network retry policy is built with its HTTP client. |
| `retry.empty_answer` | Next empty-answer retry | It is checked when a turn needs to retry an empty answer. |
| `memories` | Worker start | The running engine holds its preload list. The config list is not saved in the session file, so a respawn reads the current list. |
| `memory.index_on_restart` | Worker start | The engine reads it once, and acts on it at the first prompt of a session that ran before. |
| `append_system_prompt` | Worker start for the file list | The config list is not saved in the session file. File text is read when the prompt is built; `/model` rebuilds it, while an already-built prompt is cached. CLI `--append-system-prompt` files are saved in the session. |
| `toolkit.default`, `toolkit.child` | Session creation | The chosen toolkit is saved; changing the defaults does not move existing sessions. |
| `web.ask_dir` | Session creation | Read at each thin-client create that names no folder; existing sessions keep their folder. |
| `toolkit.kits`, `execute.description`, `llm_context.policy` | Worker start | These are held by the engine's toolkit or tool registry. |
| `toolkit.suggest.mode`, `toolkit.suggest.threshold`, `toolkit.suggest.defer_turns`, `toolkit.suggest.defer_tokens` | Worker start | Suggestion settings are config-only and are resolved when the worker runs its audit or on-mode ask. |
| `skip_agents_md` | Prompt rebuild | A running engine caches its built prompt; a new worker or `/model` rebuild uses the changed value. |
| `context.*` except `context.every_seconds`, `peer.turns`, `peer.quiet_minutes`, `objectives.*`, `llm_context.*` except `llm_context.policy`, `steer.cut_after`, `memory.index_warn_tokens`, `memory.entry_warn_tokens`, `status.line`, `web.participants.*` | Next matching turn, display, poll or write | Readers resolve these settings when they perform that operation. Session-specific LLM context and thinking values remain saved in the session. A participant's grant keeps the expiry and cap it was issued with; `web.participants.*` is what the next invite gets, and the cap and queue of a grant from before caps. |
| `session.unanswered_minutes` | Next tool call or approval | Each question reads it when it is asked, in a running session too; an open one keeps the limit it was asked with. |
| `context.every_seconds` | Next context poll | The poller checks it for each source that has no explicit interval. |
| `guardrails.*` | Next tool call or approval | Guardrail rules and disable lists are reloaded when the config file changes; rule settings take effect on that evaluation. `guardrails.parent_answers` is checked when a parent answers a question. |
| `system_one.host`, `system_one.model`, `system_one.timeout_ms`, `system_one.runs`, `system_one.judgments` | Next tool call or approval | Each ask reads them. |
| `hooks`, `bundles` | Worker start | Hooks, plugins and their bundle settings load with the engine. |
| `bundle.on_demand` | Session creation | A session saves the names that are out; an edit later changes no session there is. |
| `recap.*` | Worker start | The engine builds its recap job at start, and again when it binds a session with its own `recap.enabled` or `recap.sentences` (`--set`, see "Per-session settings") and when `/recap on\|off\|default` changes the session's own value. |
| `session.idle_exit_minutes`, `session.project_env`, `session.carry_last_answer`, `session.keep_empty`, `session.split_messages`, `session.max_children`, `session.delegate_reports`, `session.task_wakes`, `session.max_wakes` | Worker start or next matching lifecycle decision | Existing workers keep their idle-exit timer and project env; the other values are read for the next corresponding decision. |
| `session.retention_*`, `session.max_count`, `session.keep_status`, `session.sweep_interval_hours` | Next retention sweep | `chi web` sweeps on its configured schedule and on `GET /api/sessions`; `chi sessions prune` uses the values for that invocation. The sweep interval is checked on the next hub tick. |
| `schedule.*` | Next CLI run | `chi schedule add` and `chi schedule tick` read them for that run; with `schedule.auto_tick` on, `chi web`'s hub ticks on `schedule.tick_interval_minutes`. |
| `web.hidden_message_actions` | Next matching turn, display, poll or write | `chi web` reads it when a page reads its session bar. |
| `web.*` except `web.participants.*` and except `web.ask_dir` and except `web.hidden_message_actions` | `chi web` start | Restart `chi web` to change its bind address, port or page settings. |
| `log.*` | Process start | Each process holds its configured log sink and level after first use; restart that process. |
| `history.file` | Next history access | The TUI and web composer resolve its path when they read or append history. |
| `broadcast.*` | Next `chi broadcast` | Each broadcast invocation reads its targeting and triage settings. |
| `update.gem`, `update.bundles`, `update.desktop` | Next `chi update` | The command reads which components to update when it runs. |
| `update.notify`, `update.check_hours`, `update.min_age_hours`, `update.auto`, `update.restart` | `chi web` start | The update checker starts with chi web; restart it to apply changes. |
| `kitty.listen_on`, `kitty.binary` | Next pane lookup; `chi desktop refresh` or `chi update` for the helper | Read live by the worker each time it looks for a pane (`/claude pair`'s list, `/claude show`, `/claude start`'s window: [Panes](internals/panes.md)); copied by either command into the desktop helper's launch file. |
| `kitty.agents`, `tmux.*` | `chi desktop refresh` or `chi update` | These settings are copied into the desktop helper's launch file. |
| `model.profile`, `reasoning_history` | Not from config.yml | These are CLI/environment settings; `models:` and `hosts:` provide their model- and host-specific forms. |

### Per-session settings

A few core keys can be set for one session (the registry entries marked `session: true`, `Config::Entry#session?`): `chi --set KEY=VALUE` (or `chi send --new --set KEY=VALUE`, or
`POST /api/sessions` `settings`) at its creation, and `recap.enabled` later too with `/recap on`, `/recap off` or `/recap default`
(at once; `default` removes the session's own value, see [Session recap](cli.md#session-recap)). The value is saved in the session file (`config_settings`), so a
worker respawn, a continue and a fork keep it; a delegate child starts without it, on config.yml's. It goes first:

    session (--set) → CLI → environment → config.yml → default

- `recap.enabled`: `true` or `false` (also `yes`/`on`/`1`, `no`/`off`/`0`); `true` turns the recap on for the
  session even under `recap: false`.
- `recap.sentences`: `N` or `N-M` (1–10).
- `session.unanswered_minutes`: how long an approval or the model's question waits for you, in minutes; `0` = it never
  closes by itself (see [Guardrails: When nobody answers](guardrails.md#when-nobody-answers)). A `delegate` child
  doesn't get the parent's `--set` value; config.yml's holds for both.

A value is typed by its key and checked when given: `--set recap.enabled=maybe` is refused (`recap.enabled takes
true or false, not "maybe"`), and so is a key no session sets (`--set guardrails.mode=strict`: not a session
setting). The same `--set` takes a bundle's `BUNDLE.KEY` (see [Per-session settings](plugins.md#per-session-settings));
a name that is a core key is always the core one, and a bundle can't offer a setting whose `NAME.KEY` is one.
`/stats` lists a session's own values (`settings: recap.enabled=false · cost-cap.cap=3`), and `chi sessions stats
--format json` has them as `settings`.

### Environment variables

Every setting has an environment variable (except the ones the table marks
config.yml only): `SAMAGOTCHI_` plus its dotted name in upper case, with `_`
for each dot. `default.model` is
`SAMAGOTCHI_DEFAULT_MODEL`, `server.read_timeout` is
`SAMAGOTCHI_SERVER_READ_TIMEOUT`. Use them to override the file for one run or
one shell (`SAMAGOTCHI_LOG_LEVEL=debug chi`); keep lasting choices in the file.
Most settings also have a CLI flag: the dotted name in kebab case
(`--server-read-timeout 900`); `chi --help` lists them.

An environment name used as a top-level key (`SAMAGOTCHI_DEFAULT_MODEL: my-model`,
the old flat form) is not read: it warns as an unknown key with the nested one
to use (`did you mean 'default.model'?`).

A few environment variables are not settings (no config.yml key, no flag):

- `SAMAGOTCHI_SKIP_SYSTEM_BUNDLE=1` (or `true`): don't install or upgrade the system bundle
  (`samagotchi-system`) into the system memories; chi uses whatever is installed there. For isolated runs and
  specs. `chi bundle try` drops it from its sandboxed child, so the sandbox gets the system bundle installed.
- `SAMAGOTCHI_BOOT_FALLBACK`: internal. A worker's boot line sets it when the newest installed chi failed to
  load and the worker fell back to its starter's version; the worker reads and unsets it, and logs
  `boot_fallback` with the error. See [Sessions](sessions.md) (Which chi a worker runs).
- `SAMAGOTCHI_DEFAULT_MODEL_FROM_CLI=1`: internal. Set beside `SAMAGOTCHI_DEFAULT_MODEL` for a worker a
  `chi --model X` spawned: X is that run's model, which the chi its commands run must not inherit.
- `SAMAGOTCHI_LOG_STRICT=1`: an unknown log tag or a malformed log event raises instead of being dropped. The spec
  suite sets it, and a bundle's tests keep it (`Samagotchi::Testing::Sandbox`).

## Where a model setting comes from

A model's settings come in layers, and the first one set wins. Every surface reads them the same way: a turn,
`/model` and `/stats`, `chi self`, the web's chips and the start page's ⚙ panel, and a session list's ctx %. A
`models:` entry is looked up under each name the model goes by, the most specific first: the name as typed (an
alias), the alias's target (`host:id`), the part after a host prefix, then the id the host is asked for. A `served` model
(`main:served`, below) is looked up under the id its host serves now: key per-family settings by that id, not by
`served` or an alias of it (an alias's entry would apply to every model the host loads).

| Setting | Order, first set wins |
|---|---|
| `thinking` | the session's own (`/thinking`, `chi --thinking`) → `chi web --thinking` or `SAMAGOTCHI_THINKING_LEVEL` → `models:` → `hosts.<name>.thinking` → `thinking.level` in config.yml → `default` |
| `reasoning_history` | the session's own (`/reasoning-history`) → `SAMAGOTCHI_REASONING_HISTORY` → `models:` → `hosts.<name>` → the api's default (`all` on `api: anthropic`, else `turn`) |
| `steer_cut_after` | `SAMAGOTCHI_STEER_CUT_AFTER` → `models:` → `hosts.<name>` → `steer.cut_after` in config.yml → 20 |
| `profile` | `--profile` or `SAMAGOTCHI_MODEL_PROFILE` → `models:` (an unknown profile warns, and the next name is tried) → `hosts.<name>.profile` → the server's chat template → the name → `qwen36` |
| `sampling` | merged: `hosts.<name>.sampling`, then `models:` over it, key by key |
| `vision` | the provider's refusal of images in this worker (until `/model` to that model; see "Images") → `models:` → `hosts.<name>.vision` → what the server or the host's model list says |
| `window_tokens` | the server's `n_ctx` → the host's model list → `models:` → `hosts.<name>.window_tokens` → `context.window_tokens` (`--context-window-tokens`, `SAMAGOTCHI_CONTEXT_WINDOW_TOKENS` or config.yml) → 256000 |
| `llm_context_strategy`, `llm_context_apply`, `llm_context_budget_tokens`, `llm_context_cut` | each on its own: the session's own (`/llm-context`, `chi --llm-context…`) → `models:` → `hosts.<name>` → `llm_context.*` (`SAMAGOTCHI_LLM_CONTEXT_…` or config.yml) → the default |

Two rules, both intended:

- For thinking, reasoning_history, steer_cut_after and the profile, a process-wide override (a flag or an
  environment variable) beats the model's own setting: it runs every model one way for a while.
- For the window and the LLM context, the global key is the fallback whatever sets it: an environment variable
  or a flag there doesn't beat a model's or a host's setting. (`steer.cut_after` from config.yml, too, comes after
  the host's.)

Where a value came from is named as `session`, `models: KEY`, `hosts.NAME`, or the config key or environment
variable that set it.

## Model Server API

Chi talks to a model server over HTTP, the way the host's `api:` says:

- `openai`: the OpenAI chat API at `http://HOST:PORT/v1`, or at `url:` (see below). llama.cpp's
  `llama-server`, Splash, oMLX, vLLM, Ollama, hosted providers;
- `anthropic`: the Messages API, see [Anthropic Messages hosts](#anthropic-messages-hosts).

A host without `api:` (or with `api: llama_cpp`, and the `server.host`/`server.port` one when there
is no `hosts:` map) still uses the native loop, chi's old way to talk to llama.cpp, which a later release removes.

**Moving a llama.cpp host.** Each session on such a host says once what to write in config.yml:

- under its `hosts:` entry, `api: openai`. An entry with `url:` needs the `/v1` at its end;
- a `server:` section has no `api:`: write its host and port as `hosts: default:` with `api: openai`;
- behind `https` or a public name, `control_tokens: escape` too ([below](#control-tokens-in-text-control_tokens)).

Then `chi sessions restart ID` for the sessions that run. What changes: the server's own chat template writes the
prompt, so a model file whose template has no tools may work badly, and an old llama.cpp needs `--jinja`; `profile:`
does nothing; the first turn reads the conversation again, and the next answers may start a little later (in our test
about 0.3 s instead of 0.1 s). Works worse for you? Tell us at <https://github.com/dm1try/samagotchi/issues>.
To go back, remove the lines; the model then no longer sees the tool calls a session made in between.

There is no transport setting: `server.transport`, a host's
`transport:` and `SAMAGOTCHI_SERVER_TRANSPORT` were removed with the `mlx` and `omlx`
transports. Still set to `llama_cpp`, each warns at start and changes nothing (remove it);
set to `mlx` or `omlx`, chi stops with the line below. The loop follows the
model's host, so `/model other-host:model` can move a session between the two.
Workers started by plain `chi`, `chi web` or `--attach` get the same hosts, `api:` included.

**mlx-lm and oMLX** ([mlx-lm](https://github.com/ml-explore/mlx-lm)'s `mlx_lm.server`,
[oMLX](https://github.com/jundot/omlx)) are chat hosts: give them `api: openai` with their `/v1` url.
chi's own `mlx` and `omlx` transports were removed (their chat endpoint matched or beat them); a config
still naming `api:`/`transport:` `mlx` or `omlx` stops chi at start with one line saying what to write.
oMLX's default port is `8000`; an oMLX started with an API key needs `api_key_env:`:

```yaml
hosts:
  omlx:
    url: http://192.0.2.10:8000/v1
    api: openai
    api_key_env: OMLX_API_KEY
```

Name the model exactly as the server's `/v1/models` lists it (oMLX: e.g. `mlx-community--Qwen3.6-35B-A3B-4bit`;
a short name 404s): `chi models` and the `/model` picker show them. Tool calls come back as the chat API's own
`tool_calls`, and the model's reasoning as thinking.

An example with [Splash](https://github.com/incoai/splash), a fast inference engine for Macs that works well for a
local setup alongside llama.cpp:

```yaml
default:
  model: splash:incoai/Qwen3.6-35B-A3B-Splash
hosts:
  splash:
    host: 192.0.2.10
    port: 8000
    api: openai
```

A host can give `url:` instead of `host:`/`port:` (not both): `http` or `https`,
with an optional path. For `api: openai` the url is the API base as written (no
`/v1` is added); raw-prompt hosts use only its scheme, host and port. A remote
provider's key comes from the environment variable that `api_key_env:` names
(on macOS, else from the login Keychain: [API keys from the Keychain](#api-keys-from-the-keychain));
the key itself never goes into config.yml, `chi self`, logs or events, and
workers get it by inheriting the environment:

```yaml
hosts:
  fw:
    url: https://api.fireworks.ai/inference/v1
    api: openai
    api_key_env: FIREWORKS_API_KEY
```

`chi self` shows the variable and whether it is set (`api key  FIREWORKS_API_KEY (set)`), or comes from the
Keychain (`(keychain)`).

Every host with `api_key_env:` sends `Authorization: Bearer <key>` on each request (`api: anthropic`:
`x-api-key: <key>`, see [Anthropic Messages hosts](#anthropic-messages-hosts)),
so a llama.cpp started with `--api-key` works too (`chi bootstrap --key-env VAR` writes such an entry). An unset variable
fails the turn before any request (`set VAR`); a 401/403 names the variable to
check, or, on a host without `api_key_env:`, suggests adding it:

```yaml
hosts:
  box:
    host: 192.0.2.20
    port: 8080
    api: openai
    api_key_env: BOX_LLAMA_KEY
```

**Remote or local.** chi treats a host as a remote provider by its address, not
by its key: an `https` url, or an `http` IP address outside the loopback,
private (`10.*`, `172.16–31.*`, `192.168.*`, IPv6 `fc00::/7`), link-local and
CGNAT/Tailscale (`100.64.0.0/10`) nets, or an `http` name with a dot that
doesn't end in a local suffix (`gpu.example.com`). A name without a dot (`box`)
or ending in `localhost`, `.local`, `.lan`, `.home`, `.home.arpa`, `.internal`,
`.intranet`, `.localdomain`, `.private`, `.corp`, `.test`, `.box` (`fritz.box`)
or `.ts.net` (Tailscale) is local: chi doesn't look names up. A remote
host keeps its model list for 10 minutes, gets a 120-second first-token limit
and a 120-second stream-idle limit, and isn't asked for llama.cpp's `/props` (its context window and served model
come from its model list and each turn). For a local `api: openai` host
`chi self` GETs its `/models` with the same short probe timeouts
and reports up/down with the ids it serves. `remote: true` or `remote: false` on a
host decides it instead, e.g. for a llama.cpp behind an https proxy on the LAN:

```yaml
hosts:
  lab:
    url: https://llm.lab.example/v1
    api: openai
    api_key_env: LAB_KEY
    remote: false
```

A host without `port:` (and without `url:`) uses port 8080. `enabled: false`
turns an entry off without deleting it: chi skips it as if it weren't there
(not in `chi models`, never the default host; `box:model` then counts as an
unknown host prefix, see [Llama Model Routing](#llama-model-routing)):

```yaml
hosts:
  box:
    host: 192.0.2.20
    enabled: false
```

For models on that host, chi uses the chat loop (its own OpenAI chat adapter): it
takes the OpenAI base (`url:`, else `http://HOST:PORT/v1`) and streams messages plus
function schemas from `/v1/chat/completions`; the model's reasoning (`reasoning_content`)
shows as thinking. Workers, `--non-interactive` one-shots and resumed
sessions all use the loop of the model's host.

### Control tokens in text (`control_tokens`)

A model marks "here the user speaks" with special words such as `<|im_start|>` or `<|turn>`. llama.cpp's chat API reads
them as the real thing wherever they stand, so a file or a web page that holds them can pose as a message from you, and
a copy of such a file loses them. chi therefore sends these words to a llama.cpp chat host in another form,
`[[<:|im_start|:>]]`, and turns them back in the model's answer, its thinking and its tool calls. Files, tools,
hooks, saved sessions and the page always have the real text.

```yaml
hosts:
  box:
    host: 192.0.2.20
    api: openai
    control_tokens: escape   # or keep; unset: chi finds out
```

| `control_tokens:` | What chi does |
|---|---|
| unset, a local host | Asks the server's `/props` who it is, only when a request holds such a word. llama.cpp: the other form. Another server (Splash, vLLM, Ollama): the text goes as it is. No answer yet (loading, a key refused): the other form, until it says |
| unset, a remote host | The text goes as it is; nothing is asked |
| `escape` | Always the other form |
| `keep` | Never |

- **Set `escape`** for a llama.cpp chi doesn't find by itself: behind `https` or a public name (it counts as remote),
  under a url path, or behind a proxy such as llama-swap. Set it too for another server that reads these words in plain
  text.
- **Set `keep`** when you write such a word on purpose, for example `<|think|>` in AGENTS.md to switch a model's thinking.
- The words are known by their shape (`<|name|>`, `<|name>`, `<name|>`, `<think>`, `<tool_call>`, `[INST]`…), whatever the
  model. One that is no token for your model costs a few tokens more and comes back the same. In the model's own earlier
  answers, the markup of a tool call (`<tool_call>`, `<|tool_call>`) goes as it is: an older session holds its calls so.
- It covers recaps and other side requests on the host as well, a native host's too. It has no effect on
  `api: anthropic` (chi warns), and a native host's own turns have their own guard.
- It doesn't stop instructions written in plain words: a file can still *ask* the model to do something.
- A model that writes only half of such a form, or puts it in a search pattern, gets what it wrote: an `edit` then finds
  no match and says so.
- Changing the setting makes the server read a session that holds such words again, once, from the first one. The debug
  log says which form a host gets and why (`control_tokens mode=… reason=…`), never the text.

### API keys from the Keychain

On macOS a key whose variable is unset (or blank) comes from the login Keychain: the generic password with
service `chi` and account the variable's name. Apps macOS starts (the [desktop helper](desktop.md), launchd, a
`chi web` started at login) get no shell exports, so this is how their sessions reach a keyed host. The variable
still wins when it is set. Store a key once (`-w` last prompts for it, so it stays out of your shell history;
`-U` updates an existing one):

```
security add-generic-password -s chi -a FIREWORKS_API_KEY -w
security add-generic-password -U -s chi -a FIREWORKS_API_KEY -w
security delete-generic-password -s chi -a FIREWORKS_API_KEY
```

chi runs `/usr/bin/security find-generic-password -s chi -a VAR -w` when a request needs the key, with a 5 s
deadline (a locked keychain, e.g. over SSH, is a miss, not a hang). A found key is kept for the process; a miss
isn't, so a key you add works on the next turn without a restart. Create items with `security` as above: an item
made in Keychain Access or by another app may raise an "allow access" dialog the worker waits on until the
deadline (or add `-T /usr/bin/security`). An unset key's error names the `security` command;
`chi self` says `VAR (keychain)`, `chi desktop status` which keys the helper gets.
`SAMAGOTCHI_KEYCHAIN=off` turns the Keychain off for a process and everything it starts (the spec suite sets it).
Linux has no fallback: the variable only. A bundle's own tokens (`ctx.secrets`, a sign-in's) aren't kept here but in
0600 files under the state dir ([docs/plugins.md](plugins.md#secrets-ctxsecrets) says why).

### Anthropic Messages hosts

`api: anthropic` makes a host talk Anthropic's Messages API (`POST {url}/v1/messages`) through the same chat loop:
Anthropic's own API, a gateway that serves `/v1/messages`, or a local server that does (Splash). The url is the API
root **without** `/v1`, as `ANTHROPIC_BASE_URL` takes it (a url that ends in `/v1` is accepted: no second `/v1` is
added); an entry with neither `url:` nor `host:` talks to `https://api.anthropic.com`. The key goes in the
`x-api-key` header; `auth: bearer` sends it as `Authorization: Bearer` instead (a gateway or provider that wants
that), `auth: x-api-key` is the default spelled out. Exactly one of the two headers is sent.

```yaml
hosts:
  claude:
    api: anthropic
    api_key_env: ANTHROPIC_API_KEY
  gateway:
    url: https://gateway.example.com
    api: anthropic
    api_key_env: GATEWAY_KEY
    auth: bearer
  splash-msg:
    url: http://192.0.2.10:8000
    api: anthropic
```

`auth:` works on any host (`bearer` is the default everywhere but `api: anthropic`).

`chi bootstrap https://api.anthropic.com --key-env ANTHROPIC_API_KEY` writes such an entry (a gateway: its url;
`--api anthropic` / `--dialect fireworks` when the detection can't tell, see [First setup](cli.md#first-setup)).

**Claude 5.x preserved thinking:** Claude 5.x models (Opus, Sonnet and Haiku 5.5, Fable 5.1) bind each thinking
block to everything before it: the system prompt, the tools and the earlier messages. chi keeps the history
append-only, but the system prompt or the tools can change under a session: a resume or a worker respawn after
memory or AGENTS.md edits, `/model`, `/thinking`, `/toolkit`, a plugin's tools, or an `llm_context` layer stubbing
older outputs. Then the API refuses the earlier thinking once (HTTP 400 "… bound to a different conversation"); chi
asks again with Anthropic's binding controls (or without those blocks), drops that thinking from the session for
good, and no turn fails. `/stats` counts it (`thinking dropped: N blocks (preserved-thinking recovery)`), and each
time costs one extra (free) 400 and one cache write. `reasoning_history` on these hosts is `all` by default; `turn`
drops more reasoning but never needs a recovery at a turn's start. Fireworks, Splash and other non-Claude models
never see these requests. internals/anthropic.md has the details.

The loop, tools, events, hooks and UIs are the chat loop's, as for `api: openai`; only the wire differs: the
system prompt goes as the request's `system` (later system notes as user text), tool calls as `tool_use` blocks,
results as `tool_result` blocks, images as `image` blocks; thinking streams into the thinking lane; usage counts
cache reads and writes into the prompt (so `/stats` shows them). Without `default.max_tokens`, `max_tokens` is the
model list's `max_tokens` capped at 64000, else 64000 (Messages requires one). chi's OpenAI-only request fields are
never sent there; `sampling:` passes as written.

Its model list is `GET {url}/v1/models` (every page): Anthropic's shape (the window from `max_input_tokens`, images
from `capabilities.image_input`) or the OpenAI shape a gateway, Splash or Fireworks serves there (images from
`input_modalities`, `vision` or `supports_image_input`). A gateway whose list lacks an
id (a high-availability alias) takes it from the host's declared `models:`, as on any host.

**Dialects.** A provider whose `/v1/messages` departs from Anthropic's gets `dialect:` on its host (only on
`api: anthropic`; an unknown value, or a dialect on another api, warns once and is ignored). `chi self` names it on
its `loop` line. `dialect: standard` is the default written out. There is one other dialect today, `fireworks` (Fireworks' Anthropic-compatible API, directly or behind a gateway):

- the key goes as `Authorization: Bearer` (an explicit `auth:` still wins);
- thinking at an effort from `minimal` through `max` is `{type: "adaptive"}` with `output_config.effort`, without `display` (Fireworks'
  schema has none and refuses unknown fields; it returns thinking by default); a model switched to the budget form gets
  none either;
- no `cache_control` breakpoints (Fireworks caches prompt prefixes by itself);
- `x-session-affinity: <session id>` beside `Session-Id`, so a session stays on one replica, where its cache is.

A host without `dialect:` is standard Anthropic (Claude, Splash). Give each upstream kind its own host entry: when a
gateway serves both Fireworks models and Claude ids on one url, the Claude ids go on a second entry with the same url
and no `dialect:` (Claude wants `display: summarized` and the breakpoints).

```yaml
hosts:
  work-msg:                               # the work gateway's Messages route, Fireworks behind it
    url: https://gateway.example.com      # the API root, no /v1 (chi adds /v1/messages)
    api: anthropic
    dialect: fireworks                    # Bearer auth, no thinking display, no cache_control, x-session-affinity
    api_key_env: WORK_API_KEY
    # auth: x-api-key                     # only if the gateway itself wants that header
    thinking: medium                      # minimal through max → output_config.effort; off → thinking disabled
    models:
      accounts/fireworks/models/kimi-k2p5:
        price: {input: 0.6, cache_read: 0.1, output: 2.5}    # example rates: put the gateway's (no cache writes on Fireworks)
  work-claude:                            # the same gateway's Claude ids: standard Messages
    url: https://gateway.example.com
    api: anthropic
    api_key_env: WORK_API_KEY
    auth: bearer                          # if the gateway wants Bearer for Claude ids too
  fireworks:                              # Fireworks directly
    url: https://api.fireworks.ai/inference
    api: anthropic
    dialect: fireworks
    api_key_env: FIREWORKS_API_KEY
```

To manually verify a live chat-loop tool round trip, run the gated integration
spec. It requires the model to call `execute` and return the current UTC date:

```shell
SAMAGOTCHI_INTEGRATION=1 \
SAMAGOTCHI_INTEGRATION_HOST=192.0.2.10 SAMAGOTCHI_INTEGRATION_PORT=8000 \
SAMAGOTCHI_INTEGRATION_MODEL=incoai/Qwen3.8-27B-Splash \
bundle exec rspec spec/integration/chat_loop_spec.rb
```

The same test works against a llama.cpp OpenAI-compatible server by changing
the host, port, and model values. The test is skipped unless
`SAMAGOTCHI_INTEGRATION=1` is set; see [Testing](testing.md).

`default.model` (config default) and `/model` (runtime effective) pick the model; the status line and `/model`
output always render the runtime effective model (showing default when diverged). Which prompt format it gets is the
prompt profile (see "Prompt profile" below). The request's `model` field is the selector as written (host prefix
dropped).

## Prompt profile

A native host (`llama_cpp`) gets a raw prompt in one model family's format: its turn markers, tool-call
syntax, thought tags and stop sequences. That is the prompt profile, `qwen36` or `gemma4`. A wrong one is not just
worse output: a ChatML model under `gemma4` never hits a stop sequence, generates until its limit and then runs the
tool calls it made up on the way. The first of these that says something wins:

1. `--profile NAME` (or `--model-profile NAME`), then `SAMAGOTCHI_MODEL_PROFILE` (`model.profile` has no config-file
   form): for every model in the process, including one picked later with `/model`.
2. `models:` in `config.yml`, keyed by model id or alias (case-insensitive; the name as typed, alias-resolved or
   without its host prefix):

   ```yaml
   models:
     ornith-ai/Ornith-1.5-35B-A3B-GGUF:Q4_K_M:
       profile: qwen36
     my-alias:
       profile: qwen36
   ```

3. `profile:` on a `hosts:` entry, for anything that host serves:

   ```yaml
   hosts:
     box:
       host: 192.0.2.10
       port: 8081
       profile: qwen36
   ```

4. The server's chat template, on `llama_cpp` hosts: `/props` (asked with `?model=`, which a router needs) with
   `<|im_start|>` and `<function=` is `qwen36`, any other ChatML template too; `<|turn>` and `<|tool_call>` is `gemma4`.
5. The name: `qwen` → `qwen36`, `gemma` → `gemma4`.
6. `qwen36`.

An unknown value in `models:` or `hosts:` warns and is skipped; an unknown `--profile` or `SAMAGOTCHI_MODEL_PROFILE`
warns too (the CLI refuses it). The profile is resolved at start and on `/model`, then kept for the session, so the
system prompt stays the same; a server that swaps models between turns goes unnoticed until `/model` or a new chi. If
`/props` could not be read at start (server down, or 503 while loading), chi asks again before the next turn.

`/stats` and `/model` show the profile and its source (`cli`, `env`, `config (models: …)`, `config (hosts.<name>)`,
`server (chat_template)`, `name`, `default`); `chi self` shows what config says without asking the server. A chat
host (`api: openai`) formats nothing itself: its profile comes from the name and only strips thought tags.

Workers read `hosts:` (with `profile:`) and `models:` from the config file.
`--profile` reaches the worker a chi starts, but a worker that another process wakes later (`chi web`, `--attach`
after an idle exit) gets that process's environment, so put a lasting choice in config.

## Sampling

chi sends no sampling fields by default, to chat hosts (`api: openai`) or native ones, so each model runs at its
provider's defaults (llama.cpp: temperature 0.8; vLLM takes them from the model's `generation_config.json`).
`sampling:` on a `hosts:` entry or a `models:` entry sets request fields for the model's turns:

```yaml
hosts:
  work:
    url: https://llm.example.com/v1
    api: openai
    api_key_env: WORK_API_KEY
    sampling: { temperature: 0.6, presence_penalty: 1.5 }
models:
  qwen3.6-35b-a3b:
    sampling: { temperature: 0.6, top_p: 0.95, repeat_penalty: 1.1 }
```

- The fields go into the request as written; chi doesn't check the names, since providers differ (`repeat_penalty`,
  `min_p`, `dry_multiplier` are llama.cpp's; `presence_penalty` is OpenAI-style). A provider that refuses one fails
  the turn with its error (`host work rejected the request: HTTP 400: …`; one server answered a `presence_penalty`
  with "the requested logits or output transformation is not supported"): remove the last field you added from that
  host's or model's `sampling:`, or set it to `null` in the model's entry. A nested map passes through too, e.g.
  `chat_template_kwargs: { enable_thinking: false }`.
- A `models:` entry's fields win over its host's, field by field (the host can set a penalty and the model move only
  the temperature). The entry is found the way `profile:` is (the name as typed, alias-resolved or without its host
  prefix).
- `temperature: null` (or `~`) in a model's entry takes back a host's temperature, so the provider's default applies;
  it also keeps the empty-answer retry (below) at that default.
- Fields chi sets itself are refused with a warning: `model`, `messages`, `prompt`, `stream`, `stream_options`,
  `tools`, `tool_choice`, `stop`, `n_predict`, `max_tokens`, `n`, `parallel_tool_calls`, `response_format`,
  `cache_prompt`. A `sampling:` that isn't a map warns and is skipped.
- Greedy decoding (`temperature: 0`) can make a thinking model loop in its reasoning ("Let me write the reply…"
  for minutes) or end with an empty answer; set it only for a model you have watched. Qwen's own advice for its
  thinking models is `temperature: 0.6, top_p: 0.95`, with `presence_penalty` between 0 and 2 against endless
  repetition.
- The idle recap and side questions don't use `sampling:`; they send their own short output cap and no temperature.

`/model` shows what applies (`sampling: temperature=0.6 presence_penalty=1.5 (hosts.work)`), and each request's
`stream` line in the debug log carries a `sampling=` field with what was sent. The fields are read every turn, so a
`/model` switch takes the new model's. A worker reads `hosts:` (with `sampling:`) from the config file when it
starts, and `models:` each turn: after changing a host's `sampling:`,
stop the session's worker (`chi sessions stop`) for it to take effect.

## Prices

A provider that reports no cost (`usage.cost`), or reports 0, can still be priced: give the model a price under
the host that serves it, in USD per 1M tokens.

```yaml
hosts:
  work:
    url: https://gateway.example/v1
    api: openai
    models:
      rr/deepseek-v4.1:
        price: {input: 0.27, cache_read: 0.07, output: 1.10}
  openrouter:
    url: https://openrouter.ai/api/v1
    api: openai
    models:
      qwen/qwen3.8-27b: {price: {input: 0.10, output: 0.40}}   # a listed id, here only for its price
```

- `input` and `output` are required; `cache_read` and `cache_write` are optional. Each is a number >= 0; a price
  missing one of the required two, or with a value that isn't a number >= 0, warns at start and is ignored.
- An unset rate is the input rate: that overstates cached reads, and understates Anthropic cache writes (billed
  1.25x input for the 5 min cache, 2x for 1 h). Set them when it matters.
- A price is per host, since one model can cost differently on two hosts. It is looked up by the model the session
  asked for (its host and id), never by the model the host says it served.
- Each generation with the server's token counts is estimated as uncached prompt × `input` + cached reads ×
  `cache_read` + cache writes × `cache_write` + completion × `output`, over 1M. A generation with only estimated
  counts (characters / 4, no usage from the server) isn't priced.
- A reported cost wins: a generation with a non-zero `usage.cost` is never estimated. A reported 0 with a price is
  estimated (a gateway that bills elsewhere reports 0); the 0 is kept as the reported cost.
- The estimate is saved apart from the reported cost (`cost_estimate` per turn, `cost_estimate_sum` in the
  session's totals in `analytics.json`) and shows with a `~`.
- A server that sends no cached counts has its whole prompt priced at `input`: an overestimate.
- Side requests (the idle recap, `/btw`, a plugin's `ctx.ask_model`) are priced by the same rule from the price of
  the model they asked on its host: the recap's host and model (`recap.*`, else the session's), `ask_model(model:)`'s
  host. A recap using only `recap.base_url` has no host price. They count on `/stats`' own `side requests:` line,
  never in the session's `cost:`.

## Thinking

How much a model thinks before it answers. One level, `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` or `default`, set per model,
per host or for everything:

```yaml
thinking:
  level: default          # every model without its own level
hosts:
  openrouter:
    url: https://openrouter.ai/api/v1
    api: openai
    api_key_env: OPENROUTER_API_KEY
    thinking: low
models:
  qwen3.6-35b-a3b:
    thinking: off         # unquoted off works (YAML reads it as false)
```

- `default` sends nothing: the provider's or the chat template's own default, which is chi's behaviour without the
  setting. For some hybrid models that default is *no* thinking (DeepSeek V3.1 on OpenRouter); `medium` turns it on.
  `on` isn't a level.
- Order, first set wins: the session's own level, then the process default (`chi web --thinking LEVEL`, or
  `SAMAGOTCHI_THINKING_LEVEL`), then the `models:` entry (found the way `profile:` is), then the `hosts:` entry, then
  `thinking.level` in the file, then `default`. Anything else than a level warns once and counts as unset.
- **A session's own level** (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`) is saved in the session (its file's `"thinking"`), so a
  `--resume`, a respawned worker, an inherited continue and `/model` normally keep it; a plugin's fork copies it, a
  delegate child starts without it (it runs at its model's level). Explicitly choosing an alias with its own
  `models: <alias>: thinking:` in `/model` or for a continue clears the session's level; a plain model or alias without
  `thinking:` keeps it. The process default (`chi web --thinking` or `SAMAGOTCHI_THINKING_LEVEL`) can still win over
  the alias. Set a session's level with:
  - `/thinking LEVEL` in the session (`/thinking default` unsets it, `/thinking` alone shows the level and where it
    came from);
  - `chi --thinking LEVEL` on a run that starts or resumes a session (plain `chi`, `-p`, `--resume`, an attached one);
  - `chi send --new --thinking LEVEL`;
  - the web's ⚙ panel in the session bar (its Thinking row), and the start page's ⚙ panel (`POST /api/sessions` takes `"thinking": "low"`;
    anything that isn't a level answers `400 invalid_thinking`).
- `/thinking` says what level the model will actually receive when chi maps your choice to a supported effort. When
  the model's list is known, it also shows the model's levels and advertised default; an unknown, missing or failed
  list leaves that second line out.
- A model whose list says it always thinks (OpenRouter's `reasoning.mandatory`) shows no `off`; switching a session's own off to it confirms or announces a change to its lowest offered effort, while an unlisted or refused value keeps the existing notice.
- The web's ⚙ Thinking row uses the picked model's levels when its list provides them, in both the start page and
  session panels. If a requested level is not offered, the row shows the requested and nearest levels and explains
  the mapping; it still sends the requested level. If a session summary has no level list yet, its panel uses the
  model row's list, then falls back to the usual four levels.
- `chi web --thinking LEVEL` is the default for the sessions its workers run, below a session's own. A session started
  with only the env (`SAMAGOTCHI_THINKING_LEVEL=low chi send --new …`) loses the level when a worker without that env
  (`chi web`'s, say) wakes it later: use `chi send --new --thinking low`.
- A level is fixed for a turn: a change takes effect at the next turn's start. `/thinking LEVEL` sent while a turn
  runs waits for its end (as `/model X` does), and holds off that turn's warm-up. What a change costs the prompt cache,
  which `/thinking` says (and asks before the costly ones: "Changes that restart the prompt cache"):

  | Backend | A level change | Asks |
  |---|---|---|
  | native Qwen (`qwen36`) | only the prompt's tail (the thought after the cue) | no |
  | native Gemma 4 (`gemma4`) | the whole prompt is read again: `<\|think\|>` starts the system prompt | yes |
  | chat host, local (llama.cpp, Splash), a model name with `gemma` | the whole prompt: the template writes the same token | yes |
  | chat host, local, any other model | other request fields; the server keeps its cache, only the tail changes | no |
  | chat host, remote (OpenRouter, a hosted API) | Claude's thinking params are part of the cached prefix, an OpenAI effort change rewrites hidden instructions: the conversation is read again | yes |

- `models:` levels and `thinking.level` in the file are read every turn; a host's `thinking:` reaches a worker when
  it starts, as its `sampling:` does (`chi sessions stop` to change it).
- `/model` shows the level and where it came from (`thinking: off (models: qwen3.6-35b-a3b)`, `thinking: low
  (session)`), `/stats` on its `thinking:` line, `chi self` too (a session's own level first when run from its
  commands).
- The idle recap, plugins' side questions and a broadcast's triage always ask with thinking off, whatever the
  level. A model that refuses that gets no thinking fields on an `api: openai` host (its default); on an
  `api: anthropic` host, where such a model always thinks, it gets adaptive thinking at `low` effort and a limit of
  at least 4096 tokens, so the thinking leaves room for the answer; a model that refuses that too (one that takes no
  thinking fields at all) gets none, at the normal limit. What a host refused is kept for the next recap, the next
  `ctx.ask_model` on the same model, and the rest of a broadcast. A recap and `ctx.ask_model` send the session's id
  as the turns do (`Session-Id`, and `x-session-affinity` under `dialect: fireworks`); a triage sends none.
  Splash can't turn thinking off for some models (NemoChonk, Muse Glimmer) and thinks at `low` instead, so these requests
  also send it `thinking_token_budget: 0`. chi reads the model list of a server on this machine or network before each of
  them to see whether it is a Splash; no other server gets the field.

On a chat host, chi uses a fresh model list's supported efforts, when available. An unavailable level runs at the
nearest offered effort (ties go up, never to `off`), with a warning; a switch can instead rewrite the session's own level after confirmation or a notice, and an unlisted or refused value keeps it. If the
list doesn't say, `minimal` runs at `low` and `xhigh` and `max` at `high`, with a warning. A failed list read is
retried after about a minute, on a later turn; otherwise the answer is pinned per model for the worker's life. A local
server answering `/props` stays unknown. A `sampling:` override can send an effort as written instead.

What each backend gets:

| Backend | `off` | `minimal` / `low` / `medium` / `high` / `xhigh` / `max` |
|---|---|---|
| native (`/completion`), `qwen36` | an empty thought after the assistant cue | no knob: an open thought after the cue where the template has one (below), the same at each effort, one notice |
| native, `gemma4` | no `<\|think\|>` token at the start of the system prompt | no knob, one notice |
| chat host (`api: openai`) | `chat_template_kwargs: {enable_thinking: false}` and `reasoning_effort: "none"` | `reasoning_effort: <level>` |
| Messages host (`api: anthropic`) | `thinking: {type: "disabled"}` | `thinking: {type: "adaptive", display: "summarized"}` and `output_config: {effort: <level>}` |
| Messages host, `dialect: fireworks` | `thinking: {type: "disabled"}` | `thinking: {type: "adaptive"}` and `output_config: {effort: <level>}` (no `display`) |

Native `qwen36` at `default` or any effort gets an open thought, `<think>` and a newline, after the
assistant cue when the llama.cpp server's chat template writes one there (Qwen3.5 and later: its generation prompt
ends `'<think>\n'` unless `enable_thinking` is false), read from the model's `/props` (`?model=`, which a llama.cpp
router answers from the model's own server): the model thinks, as the template would have it, and its reasoning shows
as thinking, not in the answer. Without it Qwen3.6 writes an empty thought at once and never thinks. A template whose
own default is no thinking (Qwen3.5's small models think only with `enable_thinking` true) gets the open thought
too: set `thinking: off` for such a model (`models:` or `hosts:`) to keep its answers immediate. A tool call written
inside a closed thought is not run. With no template
in `/props` (an older Qwen3 or other ChatML template, a router that can't load the model, a failed probe) the prompt
ends at the cue as before. All efforts think the same: native Qwen has no effort knob, and chi says
so once (`low isn't supported by native qwen36 on HOST; it thinks, with no effort control`).

On a Messages host `default` sends nothing: the provider's own default, which differs by model (some Claude models
think adaptively but show no thinking text, their blocks still going back; others, and Splash, don't think at all). A model that refuses `disabled` and names `between_tools` in the 400 (Claude 5.x) gets `thinking: {type:
"between_tools"}` wherever `off` asked for `disabled`, from then on: the adapter keeps that per model for as long as it
lives, so a worker's turns keep it, and each side-answer client (recap, `ctx.ask_model`, a broadcast's triage) learns it
once for itself. One that refuses `disabled` without naming it gets the request again without it, as on any chat host. A model that refuses adaptive thinking
(older Claude: Haiku 4.5) is switched, once and for the worker's life, to the budget form: `thinking: {type:
"enabled", budget_tokens: B}` with B 1024 / 2048 / 8192 / 24576 / 32768 / 48000 for minimal / low / medium /
high / xhigh / max and no effort; `max_tokens` always
stays above the budget (the budget is lowered to leave 1024 for the answer, or `max_tokens` raised to 2048). A
host that refuses the thinking `display` field gets thinking without it from then on (the level still applies); one
that refuses `cache_control` gets no cache breakpoints from then on, and a `max_tokens` over the model's output
limit is sent again with the limit the host names. On any chat host, a model that refuses a sampling field
(`temperature`, `top_p`, `top_k`; Claude refuses the empty-answer retry's temperature while thinking) gets the
request again without them, and none of them after.

On chat hosts: llama.cpp honours both off switches but ignores the effort (when its `/props` says
`chat_template_caps.supports_reasoning_effort: false`, chi says so once per session and host, from the `/props`
answer the turn already fetched for the window); Splash honours both off switches where the model can stop thinking (since
1.9.3 the others think at `low`, and chi says so) and passes the effort to the
model's template, which decides: Qwen3.6's ignores it (`low`, `medium` and `high` think the same), and the server's
`--default-reasoning-effort` decides what `default` means there; OpenRouter translates `reasoning_effort` per model
(some can't turn thinking off: Qwen3-30B-A3B thinks anyway, gpt-oss refuses).

When the model thinks although the level is `off`, chi says so once per session and host
(`thinking> warning: off wasn't honoured by … (N chars of thinking)`) and logs `thinking_not_honoured` each time.
When a host answers the thinking fields with an HTTP 400 about reasoning (gpt-oss: "Reasoning is mandatory"), chi
sends the request again without them, leaves them out for that host, model and sent level from then on, and says so once.

The fields go under the `sampling:` map ("Sampling"): a `sampling:` key wins over the level's, and
`chat_template_kwargs` merges per sub-key. A `null` there drops a field the level would send, at any depth, for a
host that refuses one of them:

```yaml
hosts:
  strict:
    url: https://llm.example.com/v1
    api: openai
    thinking: off
    sampling: { reasoning_effort: null }   # sends only enable_thinking: false
```

A different level changes a native Gemma's system prompt (its token), so the next turn reads the whole context again
once; on native Qwen and a chat host only the end of the prompt changes.

## Reasoning history

Which of its own reasoning a chat host's model (`api: openai`) gets back. chi saves each step's reasoning; with it
sent back, the model goes on from its own plan between tool calls instead of working it out again (in one test a local
Qwen thought about 8x less per request and finished a small task about 40% sooner). One level, set per model or per host:

```yaml
hosts:
  deepseek-api:
    url: https://api.deepseek.com/v1
    api: openai
    api_key_env: DEEPSEEK_API_KEY
    reasoning_history: all   # with tools its API wants every earlier reply's reasoning: under turn, turn 2 fails
models:
  some-model:
    reasoning_history: drop
```

- `turn` (the default) sends the running turn's reasoning: each reply since the turn's start carries its reasoning
  as `reasoning_content` (OpenRouter takes it for DeepSeek, Qwen and other text-reasoning models). A steer, a plugin's
  nudge (check-in, agents-md) or a Continue's text merged into the turn doesn't reset it, as on a native host: the
  request after it is the one before plus the steer, so the server's prompt cache holds. A turn that goes on by itself
  (a reminder, a context wake, a delegate report's wake) sends nothing of the one before it, an interrupted reply's
  partial thought included. A **step-limit Continue** is the same turn going on: it keeps the reasoning of the run it
  continues (back to the first run of a chain of Continues), so its first request matches the last one before the
  limit and the server's prompt cache stays warm; Continue's text keeps it too. A `!cmd` run while the step-limit
  question stands is a user message added after the run: the reasoning before it goes, and that Continue reads the
  conversation again once (a re-prefill on a local server). After a `/model` change while the question stands the
  Continue starts afresh (no other model's reasoning is sent).
- **A stock Qwen template (Splash, vLLM, SGLang; llama.cpp with Qwen's own template)** renders an earlier reply's
  reasoning only after the last user message: a steer hides the reasoning before it whatever chi sends, and the
  prompt changes there. `sampling: {chat_template_kwargs: {preserve_thinking: true}}` on the host renders every
  reasoning chi sends (a reply sent without any renders an empty think block; adding it restarts the prompt cache
  once). What it costs by level, with it on: under `turn` a steer no longer re-reads the turn, but each new turn still
  reads the conversation again from the previous turn's first reply (that turn's reasoning leaves the request); under
  `all` every request extends the one before (append-only), at the cost of a prompt that keeps the reasoning of every
  turn. Without it (the template's default) both re-read from the reply before each user message. A strict server
  that rejects unknown fields ("Unrecognized request argument supplied: chat_template_kwargs": OpenAI proper, some
  gateways) fails every request with it, so set it only on a host you know takes it.
- A **direct DeepSeek API** host (`api.deepseek.com`) with tools wants the reasoning of every earlier reply, earlier
  turns included, and answers HTTP 400 without it: under `turn` every turn after one that thought fails. Set
  `reasoning_history: all` there (the example above). DeepSeek through OpenRouter takes `turn`.
- `drop` sends none (what chi did before this setting).
- **On an `api: anthropic` host** the reasoning goes back as the answer's own content blocks, verbatim (thinking
  blocks with their signatures, in their order among text and `tool_use`), not as `reasoning_content`. The default
  there is `all`: Claude keeps earlier turns' thinking in context, and leaving it out would rewrite the cached prefix
  each turn (a Qwen template on Splash drops earlier turns' reasoning itself, so `all` costs nothing there). `turn`
  leaves earlier turns' thinking blocks out (their text and calls stay), and `drop` counts as `turn`: the running
  turn's thinking blocks always go back (a tool loop with thinking needs the last reply's). An interrupted reply, or
  one whose tool calls never got their results, goes back as plain text without its blocks.
- `all` sends every reply's reasoning, earlier turns too. It sends only the field: a local template that leaves out
  earlier turns' reasoning (Qwen's) needs `preserve_thinking` as well (above).
- Order, first set wins: the session's own level, `SAMAGOTCHI_REASONING_HISTORY` (the whole process; for A/B runs),
  the `models:` entry (found the way `profile:` is), the `hosts:` entry, then `turn` (`all` on `api: anthropic`). Anything else than a level warns
  once and counts as unset. A host's level reaches a worker when it starts, as its `sampling:` does.
- **A session's own level** (`drop`, `turn` or `all`; an explicit `turn` counts as its own) is saved in the session
  (its file's `"reasoning_history"`), so a `--resume`, a respawned worker, a continue and `/model` keep it; a plugin's
  fork copies it, a delegate child starts without it. Set it with `/reasoning-history LEVEL` in the session
  (`/reasoning-history default` unsets it, `/reasoning-history` alone shows the level and where it came from) or the
  web's ⚙ panel in the session bar (its Reasoning row, shown on chat hosts only). There is no start flag: a fresh session runs
  the command before its first turn at no cost. A change takes effect at the next turn's start; sent while a turn runs
  it waits for its end.
- What a change costs the prompt cache (`/reasoning-history` says so, and asks first when it costs: "Changes that
  restart the prompt cache"):

  | Change | Cost |
  |---|---|
  | `drop` ↔ `turn` | none: a turn's first request carries no reasoning under either |
  | to or from `all`, once an earlier reply has thinking | every earlier reply gains or loses its reasoning: a server that renders it (hosted APIs, llama.cpp's default template) reads the conversation again from the first earlier thought |
  | nothing thought yet, the same level, or a native host | none |

- The native loop (`/completion`) ignores it: it always keeps the running turn's reasoning, a mid-turn steer included,
  and a step-limit Continue keeps the thoughts of the run it continues, a mid-turn steer's earlier ones included.
- When a host answers a request that sent reasoning back with an HTTP 400 about reasoning, chi asks again without it,
  sends none to that model from then on (until the worker restarts) and says so once. If the request without it is
  refused too, the thinking fields get the same fallback ("Thinking") and the reasoning goes back on the next step.
- `/model` names a level that isn't the default (`reasoning history: drop (models: some-model)`, `all (session)`),
  `/stats` shows it on its `reasoning history:` line (chat hosts only), and `chi self` on its `reasoning history` row
  (a session's own level first when run from its commands).
- Claude via OpenRouter signs its reasoning (`reasoning_details`), which chi doesn't keep: it gets the plain text,
  and the fallback above covers a refusal.

## Changes that restart the prompt cache

`/model`, `/llm-context`, `/thinking`, `/reasoning-history` and `/toolkit` ask before a change that makes the server
read the conversation again: a switch to another model (a plain name, `--default`, `--alias N`, `clear`; the new model
has no cache of the conversation), `forget` turned on or off and a layer with applied stubs turned off ("LLM context:
a session's own strategy"), Gemma's thinking switch, a remote chat host's thinking fields ("Thinking"), a change to or
from `all` once an earlier reply has thinking ("Reasoning history"), and any change to the declared tools, which start
every request ("Toolkits"). They ask only when what the next turn runs under really changes (`/model` naming the model
it already runs, by its resolved ref, doesn't ask, unless images would be tried again: below). Cache-cost questions
require a model reply; a model switch's session-setting effects can ask even in a fresh session. A `/model` name is
checked first: an unknown host or a bad alias is an error at once, not a question. The question lists each setting the
switch would change; once it is applied, each is a line in the conversation (`model> …` in a terminal), not in the
command's reply. The budget is fitted to the window chi knows without asking the model server: the host's model list,
else `window_tokens` in config.yml (so also on a native host, or when the list can't be read). A thinking level is
only changed when the list says what the model offers.

When a conversation has images and the target model is known not to see them, `/model` also warns that its images
will be sent as text lines saying "not sent", with the reason chi knows. It asks even without a cache cost, and posts
the line as a notice after Apply or an unattended switch (including a served-model change). There is no image warning
when the current model already gets them as text lines (it is known not to see images, or its provider refused them),
or the target's capability is unknown. A continuation doesn't copy the conversation's images, so it has no image warning.

When the target's provider refused images earlier in this worker ("Images"), `/model` says that they will be sent as
images again: `box:x refused images at 00:58: the 2 images in this conversation will be sent as images again.` It asks
first, also when the target is the model the session already runs, since the prompt changes from the first image on; the
same line is in the conversation once applied. A host that goes back to a refused model by itself (`main:served`) doesn't
try again: the warning about text lines comes, naming the `/model` that does.

- The reply says when the cost lands and changes nothing yet: the change itself costs nothing, the next turn pays
  (`The next turn starts without a prompt cache: qwen-3.5 reads the whole conversation again (about 41k tokens).`;
  for reasoning history, `The next turn reads the conversation again from the first changed reply`). The parenthesis
  can also hold how many of those tokens the last request read from the cache (`176k of them cached now`, when the
  provider reported cached reads, left out when it reported none) and, when the model that will read the conversation
  again has a configured price, the cost of reading those tokens uncached at its input rate
  (`≈$0.27`, left out when no price is configured; for `/model` it is the new model's price). The size is an
  estimate, left out when unknown. On `api: anthropic`, a full-prefix change also says preserved thinking in replies
  is dropped from then on. The agent's plugin_reload card says the same sentence — `If its tools or prompt text
  change, the next turn reads the whole conversation again (about 41k tokens, 176k of them cached now, ≈$0.27).` —
  before its rights sentence, only when the session has a model reply (`plugin-switch`).
- `Nothing has changed yet: send /thinking low --yes to apply.` names the line that applies it.
- `--yes` (or `-y`, anywhere after the command) applies it at once.
- The attached terminal puts the `--yes` line in the next input: Enter applies it.
- The web shows the question as a yellow warning block: its title (`Switch to qwen-3.5?`, `Switch thinking to low?`,
  `Change the LLM context?`, `Change the toolkit?`), the same cost sentence ending `Nothing has changed yet.`, and one
  solid button that sends the `--yes` line (`Switch model`, `Switch thinking`, …). Another tab, and an older worker's
  question, show the reply as a plain bubble with **Apply (restarts the cache)**. The session bar's ⚙ panel is already
  an explicit choice: a tap sends the `--yes` line, and its note says what a change costs, in the same words. Command
  bubbles are page-only, so the block is gone after a reload.
- Only a person at a web tab or a chi TUI is asked. `chi send ID "/thinking low"`,
  `chi -p "/thinking low" --non-interactive`, a delegate, a plugin and a card's action
  apply directly, since nobody would see the question; so do the start flags (`chi --thinking`, `--model` and
  `--llm-context` on a resumed or attached session send `/thinking LEVEL --yes`, `/model NAME --yes` and
  `/llm-context … --yes`).

## Llama HTTP Timeouts

Long-running llama.cpp completions can exceed Ruby's default HTTP read timeout.
Raise these to avoid premature request failures:

- `server.open_timeout` (default: `10`, env `SAMAGOTCHI_SERVER_OPEN_TIMEOUT`) connection timeout in seconds.
- `server.read_timeout` (default: `600`, env `SAMAGOTCHI_SERVER_READ_TIMEOUT`) response read timeout in seconds.
  Either timeout at `0` (or anything not a positive number) is its default, on every host.

```yaml
server:
  open_timeout: 10
  read_timeout: 900
```

A streamed answer also has a **first-token limit**: the seconds it may take to show its first text, reasoning or
tool call. A remote provider can keep a queued request open for minutes with SSE keep-alive comments
(OpenRouter's `: OPENROUTER PROCESSING`), which reset the read timeout, so only this limit ends the wait. The
turn then fails with `no answer from host <name> within 120s (first_token_timeout); …` and is not retried.

```yaml
hosts:
  openrouter:
    url: https://openrouter.ai/api/v1
    api: openai
    api_key_env: OPENROUTER_API_KEY
    first_token_timeout: 180   # seconds; 0 = off
```

`hosts.<name>.first_token_timeout` wins over `server.first_token_timeout` (`SAMAGOTCHI_SERVER_FIRST_TOKEN_TIMEOUT`),
which applies to every host. With neither set, remote hosts (see "Remote or local" above) get 120 seconds and local
servers no limit: a long prompt evaluation is normal there, and the read timeout catches a dead server.

Once a stream has shown something, a **stream-idle limit** watches the rest: the seconds it may go without showing
more text, reasoning or a tool call. Keep-alive comments don't count, so an answer that stops mid-way is no longer
held open until the read timeout. A stalled stream is closed and asked again like a dropped one (`↻ retrying
(stream dropped) …`, its partial output dropped; see "Retries" below); once those run out the turn fails with `the
model's stream stalled on host <name>: no output for 120s (stream_idle_timeout); …`. The end of an answer (a finish
reason, the usage chunk, Anthropic's `message_delta` and `message_stop`) restarts the clock too, so a slow trailing
usage chunk doesn't void a complete answer.

```yaml
hosts:
  openrouter:
    stream_idle_timeout: 300   # seconds; 0 = off
```

`hosts.<name>.stream_idle_timeout` wins over `server.stream_idle_timeout` (`SAMAGOTCHI_SERVER_STREAM_IDLE_TIMEOUT`),
which applies to every host. With neither set, remote hosts get 120 seconds and local servers no limit: a local
server may stream nothing while it buffers a long tool call's arguments.

Every chat request carries the session's id as a `Session-Id` header (next to `User-Agent: chi/<version>`). A
gateway that spreads requests over several providers can key on it to keep one conversation on one provider, so
prompt caches hit and every turn is answered by the same model. Servers that don't know the header ignore it.

Chat requests for a Claude model (an id containing `claude`, such as `anthropic/claude-sonnet-5.5`) on a remote
OpenAI-compatible host get two prompt-cache breakpoints (`cache_control` on the system prompt and on the last
message), so each step reads the earlier prompt from Anthropic's cache instead of paying for it again. The system
prompt goes as two text parts, the breakpoint after the first: everything sessions share, then the model, working
directory and session lines, so a new session reads the shared part from the cache as well; the debug
log's line shows `cache=on`. A provider behind a gateway may still not cache: check the cached tokens in `/stats`.

Anthropic drops a cache entry 5 minutes after its last read, so a session you come back to after a longer pause
writes its prompt again. `cache.ttl: 1h` keeps the breakpoints an hour (the log shows `cache=1h`); a write then
costs 2× the input price instead of 1.25×, so it pays off when you often pause 5–60 minutes between turns.
`cache.key: session` sends the session id as `prompt_cache_key` (OpenAI's API and OpenRouter only; the log shows
`cache_by=session`), which OpenAI uses to route a conversation to the machine that holds its cache:

```yaml
cache:
  ttl: 1h        # 5m (default) or 1h
  key: session   # off (default) or session
```
 Each request's own counts are in the debug log's `generation_completed` line:
`prompt=` (its prompt tokens), `cached=` (read from the server's cache), `cache_write=` (written to it, when the
server reports writes) and `reprefill=` (of the previous request's prompt on the same model through the same host,
what the server prefilled again: an `llm_context` edit's cache break, or anything else that rewrote the prompt's
middle; only when the server reports a cached count, and not on the first request after a warm-up; a `/model` to the
same model on another host is the switch's prefill, not a re-prefill). It also has what the server reports of the
answer: `out=` (the tokens it wrote) and, from a server that drafts tokens ahead (llama.cpp's `timings`), `draft_n=`
(drafted) and `draft_accepted=` (kept); each is left out when the server doesn't report it. Recap and side requests log theirs as `recap request_usage`.

## Llama Model Routing

To explicitly route requests to a named model in llama.cpp, set:

- `default.model` (required; env `SAMAGOTCHI_DEFAULT_MODEL`, `--model` per run): model name/id sent as the `model`
  field of each request.

When `default.model` is unset or blank, Samagotchi fails fast with a clear startup/configuration error.

**The default host** is the host named `default`, else the first one under
`hosts:` (without `hosts:`, the `server:` section).

With several `hosts:`, `host:model` (or an alias naming a host) pins the host.
An unqualified model name goes to the default host when its `/models` list has
that exact id, else to the first host in `hosts:` order whose list has it, else
to the default host. A host's declared ids (`hosts.<name>.models`, below) count
as listed. Only exact ids count, never a substring: `/model gemma` on
a box that lists `gemma-4-26b` needs `box:gemma` or the exact id. The lists are
known only after `/models` ran (nothing is fetched before the first turn), so
until then an unqualified name (or an alias's unqualified target) goes by the
lists last saved on disk (`model_lists.json`, what `chi models`, `/models` or the
web last listed, at most a week old) the same way, else to the default host,
unless a host declares it; use `host:model` to pin one. A **remote** host (an `https` url or a public address; see "Remote or local") keeps its model
list for 10 minutes (60s for local hosts).

**The context window** (what the context status and `ctx=` count against) comes from,
first to last:

1. the running server (llama.cpp's `/props` `n_ctx`; a remote host isn't asked),
2. the window the host's model list gives (`context_length`, `context_window`,
   `max_model_len` or llama.cpp's `meta.n_ctx`),
3. `models.<key>.window_tokens` (the key as `sampling:` looks a model up), else
   `hosts.<name>.window_tokens`,
4. `context.window_tokens`, else 256000.

The settings only fill in when the server and its list report nothing: what the
server runs with is the window that counts. The model list is asked once, with no
retries (a chat request's `retry.*` back-off doesn't apply), and a failed list is
remembered for the list's keep time, at most 60 seconds, with one `list_failed`
warning: a host whose `/models` fails doesn't hold a turn, which goes on with
these settings. When an earlier list was read, a failed refresh keeps using it
(its window) until a later refresh works. Set one for a provider whose list has no window:

```yaml
hosts:
  work:
    url: https://llm.work.example/v1
    api: openai
    window_tokens: 131072
models:
  qwen3-8b:
    window_tokens: 32768
```

Only `:` names a host: `/` is part of a model id (`openai/gpt-4o` is an
OpenRouter id and goes to the default host as written, even with a host named
`openai`). A `default.model`, an alias or a saved session that still says
`host/model` gets a warning at start; fix it with `host:model`. A `:` in a model
name is often part of the id (`qwen3:8b`, `mistral:7b`,
`unsloth/Qwen3-8B-GGUF:Q4_K_M`), so the part before the first `:` picks a host
only when it is a configured host's name. chi warns at start about a host named
like a model family (`qwen3`, `llama`, `gemma`, …): `qwen3:8b` would go to that
host as `8b`. An unknown prefix is refused with an
error naming it and the configured hosts (with a "did you mean" for a near
miss) when either
- the rest is an `org/model` id (`nosuch:anthropic/claude-sonnet-4`), or
- the prefix is a hosted provider's name: `openrouter`, `openai`, `anthropic`,
  `google`, `gemini`, `groq`, `xai`, `together` or `fireworks`
  (`openai:gpt-4o` with no `openai` host).

The check applies wherever the model comes in: `--model`, `default.model`, an
alias, `/model`, `chi send --new --model`, the web's new-session model and a
delegate's model. Any other unknown prefix (`nosuch:x`) is sent to the default
host as the model id.

### The model a host serves now (`served`)

A local server that serves one model at a time (Splash, a single-model llama-server or vLLM) can be named by
what it serves now instead of by an id: `host:served` (`main:served`; a bare `served` is the default host's). Then
a model swap on the server needs no config edit, and the sessions (and their schedules) follow it.

```yaml
default:
  model: main:served
model_aliases:
  splash: main:served
```

- **What it resolves to:** the one id the host's own `/v1/models` lists now. The declared ids
  (`hosts.<name>.models`, below) never count. A host that lists none or several (OpenRouter, a gateway,
  api.anthropic.com) refuses it: the turn fails with `host main lists 3 models (a, b, c); served needs exactly one:
  pick one with /model`.
- **Saved as written:** a session saves `main:served`, never the id, so a resumed, continued, forked or scheduled
  session resolves again. Each turn records the model it ran on (`/stats` has a segment per id).
- **Checked at each turn's start:** one short `GET /v1/models` before the turn's prompt is built (a few ms on a
  local host; never on a page or Bridge read, which show the id last listed). A change works like a `/model` nobody
  typed: the prompt is rebuilt, the overlays, notes and profile follow, and the turn shows `host main now serves Y
  (was X)`. A `--profile` given at start stays. The session's own settings stay too, since you picked nothing: a
  context budget over the new model's window leaves a line (`Y's window is 128K: your budget 200K stays, but the
  window is the limit`), and a thinking level it doesn't offer is mapped per request with its usual notice.
- **A swap mid-turn:** the host refuses the next request, and the turn fails with `host main no longer serves X (it
  serves Y now): send again to continue on Y`. The next turn follows.
- **A host that is down** keeps the id last known (the turn then fails as before, `can't reach host main …`).
- **Settings key by the id it runs** (sampling, thinking, window, profile, prices, model notes, overlays,
  `guardrails.small_models`), as if you had typed that id.
- **The system prompt** names both: "this session runs on main:q8 (main:served: whatever host main serves; …)".
- **Thinking replay on `api: anthropic`** (the `splash-msg` host above, where `reasoning_history` defaults to `all`):
  a served change replays the earlier turns' thinking to the new model as `/model` does.
- **The word is reserved:** an alias named `served` is ignored with a warning at start.
- **Sessions pinned to an explicit id don't follow**: a turn the host refuses as not served fails as before, and
  when the host lists one other model now the line ends `; host main serves Y now: /model main:served follows it`
  (one short listing; nothing switches). `/model main:served` moves the session.
- **Side requests follow too:** System 1 (`system_one.model: served`), `recap.model`, `broadcast.triage_model`,
  `ctx.ask_model(model:)` (btw, a block fix, the objectives' check) take `served` like a session's model. They
  list the host at most every 30 s (a broadcast lists once, in its own process, and a recap asks the id last
  listed), and a host that refuses the id as not served is listed again and asked once more with the new one
  (not a broadcast's), within what is left of the first ask's time. A host that is down fails these fast for 30 s
  after a failed listing (a turn's start always lists). A `base_url:` recap or triage names no host, so
  `served` means nothing there.
- **Records name the id that answered**, never the word: System 1's judgments and runs, objective checks, recaps,
  broadcasts, `ask_model`'s log lines. When it isn't known a record says `model_unknown` and keeps the word in
  `model_configured`.
- **Where you see it:** chi web's model picker, `chi models` and `/models` offer `host:served` for a host whose own
  listing names exactly one model, as its host's first row: the picker shows `served` with `now <id>` (its tooltip
  says the id is as of the hosts' last listing, up to 60 s old), `chi models` prints `main:served → <id>`,
  `/models` prints `served → <id>` under the host, with any alias of it (`--format json` marks the row
  `served: true`). A host listing none or several gets no such row. A served session's info bar shows
  `served · <id>` (its tooltip `main:served → <id>`), the status row `model=main:served·<id>`, `/model`
  `runtime model: main:served → <id>`, `/stats` a `model:` line `main:served (now <id>)`, and `chi self`
  `main:served → <id>` (or why it can't run). The id is what the session ran on last (a session no worker runs:
  its last turn's), and changes at the next generation after a swap.
- **Aliases of one model count as several:** Splash's `--served-model-name` names are listed as more
  `/v1/models` entries (each with `root:` the loaded id), and such a host is refused like any other listing
  several. Pick one id with `/model`, or drop the extra names.

Upgrade every chi that reads this config.yml before writing `served` into it: an older chi sends `served` as the
model id, and its turns fail.

This is not the `served:` key of a declared model (next section), which lists the ids a gateway may answer with.

### Models a host serves but doesn't list

A gateway can serve ids its `/v1/models` never lists (round-robin aliases such
as `rr/deepseek-v4.1`). Declare them under the host:

```yaml
hosts:
  work:
    url: https://gateway.example/v1
    api: openai
    api_key_env: WORK_API_KEY
    models:
      rr/deepseek-v4.1:
      rr/qwen3.8-27b:
```

A plain list says the same: `models: [rr/deepseek-v4.1, rr/qwen3.8-27b]`. Ids are
full ids (no globs), matched case-insensitively. A declared id is known on its
host whatever the host lists:

- `work:rr/deepseek-v4.1` never gets the "host 'work' doesn't list model" warning,
  and the host isn't re-listed for it (`chi send --new --model`, delegates).
- A bare `rr/deepseek-v4.1` goes to `work` as if `work` listed it, also before
  any `/models` and in a session's worker. When several hosts list or declare an
  id, the default host wins if it is one of them, else the first in `hosts:`
  order; two hosts declaring one id get a warning at start saying which one a
  bare id goes to. `host:id` still pins a host.

**A gateway that answers with another model.** A round-robin id is served by one
of its targets, and the reply names that one (`fireworks/deepseek-v4.1`), so chi
marks every turn as served by another model than asked (the web's `⚠`, the status
line's `(served; asked …)`, `/model`'s `served:`). `served:` lists the models the
host may answer with, as exact ids (any case), or `any`:

```yaml
hosts:
  work:
    models:
      rr/deepseek-v4.1:
        served: [fireworks/deepseek-v4.1, baseten/deepseek-v4.1]
      rr/qwen3.8-27b:
        served: any
```

A served model it names is no mismatch: the web and the status line keep the name
you asked for, and `/stats` names the served model without "(asked for …)". One it
doesn't name is still marked. `any` gives that check up for the id.

**Root `models:` vs `hosts.<name>.models:`.** The root `models:` holds settings
by model name (sampling, thinking, window, profile…), on whatever host the model
runs on; it says nothing about which host serves a model. `hosts.<name>.models:`
says which models that host serves. Keep settings in the root one.

### Model aliases

`model_aliases:` maps a name to a model id or `host:model`. An alias works
wherever a model name does (`--model`, `default.model`, `/model`, the web's
new-session model, `chi send --new --model`, a delegate's or fork's model, the
`models:` keys) and the server is sent its target:

- Aliases apply once. An alias whose target is another alias sends that name as
  written, and chi warns about it at start ("aliases don't chain").
- `host:alias` applies the alias on that host. When the alias's target names
  another host, the model is refused (`alias 'tiny' names host 'box', not
  'openrouter'`).
- An alias named like a real model id shadows that id, also as `host:<id>`.
- A session stores the resolved ref (`box:your-small-model-id`) plus the name it
  was typed as, so a resumed session keeps its model when an alias is
  retargeted, and `models: {small: …}` still applies to it.
- A running session keeps the model its alias named when you switched; Continue
  or a new session follows a changed alias.

Fresh-create switch effects use one parsed alias/ref for the session, effects and
notice. They run in every way a session is created (a terminal, `chi scratch`,
`chi send --new`, the web, an ask, a plugin's fork), when the request names a
nonblank model, the new setup has its own thinking or LLM-context values, and the
model isn't the one its parent session runs on (a same-model fork keeps its copied
values and asks no host). A create keeps the level you
give rather than clearing it just because the alias has its own `thinking:`; the
model-fit effects still apply (the nearest offered level, the lowest effort for an
always-thinking model, and a budget capped to the window). An omitted or blank model
uses the default without probing or changing a requested level. A delegate and a
Verify fresh child have no thinking or LLM-context values of their own, so there is
nothing to fit. Continue fits the previous link's values by its own rule (an alias
with its own `thinking:` clears them). A one-shot `--resume ID --model X` is no create
and no switch: its fitted values are for that run, said on stderr with `(this run only)`,
and the session keeps its own. Each change is a line in the new
conversation, after a warning for a model its host doesn't list.
- The session bar, `/model` reply, terminal status row and `chi sessions stats`
  show the active alias first and keep its resolved ref alongside it. Without
  an alias they show the ref; a served-model display keeps its `served · id`
  label. Participant views do not expose the owner's alias.

## Llama Network Retry Behavior

Transient network failures are retried automatically with exponential backoff.

- Default retries: `5` (up to `6` total attempts including the first call).
- Default backoff: `0.5s`, `1s`, `2s`, `4s`, `8s`.
- Retry scope: transient network errors (timeouts, reset connections, broken pipes, EOF/socket reachability
  failures, a TLS handshake that drops: `SSL_connect … unexpected eof while reading`), HTTP 429 and HTTP 500/502/503/504/529. A `Retry-After` header replaces the backoff delay; one longer than
  60s is not waited out and the error is reported instead.
- An HTTP 402 about credit held by in-flight requests (OpenRouter reserves credit for each running request, so
  one session's long request can make another's fail) is retried like a 429, 20s apart unless `Retry-After`
  says otherwise: with the default `retry.max` that is about 100s. With `retry.max: 0` it fails at once.
  Not when its `metadata.reason` is `weight_exceeds_budget`: that request alone is larger than the key's credit
  budget, so it fails at once (lower `default.max_tokens` or raise the key's limit).
- A refused connection (nothing listening) is not retried: the turn fails at once with `can't reach host <name> at
  <address> (connection refused) — is the server running?`.
- Nor is a TLS handshake that can't work, which fails at once saying what to check: a certificate chi doesn't
  trust (`certificate verify failed (self-signed certificate)`, `unable to get local issuer certificate`, an expired
  one: set `SSL_CERT_FILE` to a CA bundle that has the gateway's CA), a certificate for another name (`hostname
  mismatch`: check the host's `base_url`), or a server that doesn't speak TLS there (`wrong version number`: an
  `https://` base_url on a plain HTTP port; should it be `http://`?).
- A stream that has already produced output is never retried at the transport (the retry would repeat it). The
  chat loop (an OpenAI-compatible host) drops the partial reply and asks again for the whole step, from the same
  conversation, at most twice (at most `retry.max` times when that is smaller: `retry.max: 0` turns it off), after
  the same backoff, reported as a retry (`↻ retrying (stream dropped) …`); once those run out the turn fails with
  the error, as before. A stream that stalled past its `stream_idle_timeout` is asked again the same way. A refusal,
  a first-token timeout, a provider error and a cancel are never retried this way.
- One provider error is asked again at once: a request refused as too long. The context trims that wait
  (`llm_context.strategy`) all go in, chi shortens old tool outputs ("LLM context: chi's own cut"), and the same step
  is asked once more (`↻ retrying (conversation too long, trimmed)`), so the turn keeps its work. `retry.max` doesn't
  count for it. With nothing to trim or shorten, or when the second request is refused too, the turn fails and is
  rolled back.
- Cancellation (`Ctrl-C`) is never retried.
- A host's model list (`GET …/models`) is not retried: it is a side lookup (see "The context window").

Configuration:

- `retry.max` (default `5`, env `SAMAGOTCHI_RETRY_MAX`): number of retries after the first failed attempt; it also
  caps a dropped stream's asks-again (at most 2), and `0` turns those off too.
- `retry.base_delay` (default `0.5`, env `SAMAGOTCHI_RETRY_BASE_DELAY`): backoff base delay in seconds.
- `retry.max_delay` (default `8.0`, env `SAMAGOTCHI_RETRY_MAX_DELAY`): cap for backoff delay in seconds.

```yaml
retry:
  max: 5
  base_delay: 0.5
  max_delay: 8.0
```

`retry.empty_answer` is a different thing: the request worked, but the model's answer had no visible text and no
tool calls (thinking only, or nothing; a thinking loop cut by the provider's output cap looks like this). chi then
asks again in the same turn with a hidden note ("your last reply had no visible answer…"), at `temperature: 0.6`
unless `sampling:` sets one; the terminal prints `↻ empty answer, asking again (1/1)` and the web shows it as a row of
the step. `retry.empty_answer` (default `1`, at most `3`, env `SAMAGOTCHI_RETRY_EMPTY_ANSWER`, no CLI flag) is how
many times per turn; `0` ends the turn at the empty answer as before. An answer cut because the context is full
(90 % or more) is not retried. When the retries run out the turn ends with no answer: every UI shows one muted line,
`no answer: the model returned nothing (after 1 retry)`, and the model is told on its next turn with a hidden note;
no made-up answer is saved.
A provider that refuses the answer (a Messages host's `stop_reason: refusal`, or an OpenAI-compatible host's
`finish_reason: content_filter` with no text) is not asked again: the turn ends with no answer (text streamed before
a Messages refusal is not kept), every UI shows `no answer: refused by the provider (cyber)` (the category from
`stop_details`, when there is one), and the hidden note says the answer was refused. A `content_filter` stop after
some text keeps that text as the answer, followed by `[cut off by the provider's content filter]`, and is not asked
again either. Tool calls that come with either are not run.
A generation a plugin cuts while it streams (loop-guard's thinking watch, or any `stop_generation`,
[hooks.md](hooks.md#watching-the-stream)) uses the same budget: `↻ cut by loop-guard, asking again (1/1)`, and with
none left the turn ends as cancelled (hook).

Assist-mode UX:

- While waiting, a retry shows in the activity row (the web's timing line words it the same):
  `↻ retrying (503) in 4.0s, 2/5`: why (the HTTP status, the error's short name such as `ECONNREFUSED`, or
  `stream dropped`), the wait, and the retry of all there will be.
- If retry attempts are exhausted, the submitted prompt is restored into the input editor so you can edit and resubmit.

## Messages during a running turn: steer and cut

A message for a running turn goes in at its next step and cuts nothing. A message sent as a cut (`/cut TEXT` in a
terminal or the web composer, `chi send --cut`) cuts the model's generation once it has streamed only thinking for
that model's cut wait (`steer.cut_after` seconds, default `20`, `0` = never; counted from its first thinking token,
so the wait for a busy server doesn't count) and still does, and the model starts the step again with the message
(`↪ cut in for your message`). One that comes earlier cuts once the thinking passes it, unless the step ends first
and the message goes in there. A plain message (from the web composer, `chi send` without `--cut`, a parent agent)
never asks for a cut, nor does a queued one (`/queue TEXT`, `chi send --queue`, `ctx.sessions.send(…, delivery:
:queue)`), which runs as a turn of its own after the running one. Such a cut spends no `retry.empty_answer` attempt and sends no hidden note; only the cut
thinking is lost. A generation that has streamed visible text or a tool call is never cut, and a plugin's steer
(`ctx.steer`, `ctx.sessions.send`) never cuts.

A message that would go in at the next step (any but a queued one, one with images or a participant's) also ends a
`task_wait` or a `delegate_result` (and `delegate`'s own wait) the model is blocked in, within half a second: the task
or the child keeps running, the model is told a message waits, reads it at once and decides whether to wait again. It
also moves a running `execute` command to a background task early, once the command has run 3 seconds (a command that
ends sooner just returns its result): the result says `Still running at the 4s mark: a message from the user is
waiting …` and names the `task_id`, and `task_wait` waits for it as for any hand-over. With `execute.on_timeout:
kill`, and in a participant's pair turn an `execute` is never handed over early (they kill at the limit), nor is a `!cmd`
(a message waits for it until it ends or reaches the limit). A plugin's steer and a delegate child's report don't end any of them.

The wait resolves per model, in this order: env `SAMAGOTCHI_STEER_CUT_AFTER`, then
`models.<key>.steer_cut_after`, `hosts.<name>.steer_cut_after`, `steer.cut_after` in config.yml, then 20. `0` means
never cut (a slow local thinker is left alone); a bad value warns and is ignored, like the other keys here.

```yaml
steer:
  cut_after: 20   # seconds of thinking-only output before a cut may land; 0 = never

hosts:
  splash:
    host: splash.lan
    steer_cut_after: 0   # never cut: a slow local thinker

models:
  qwen:
    steer_cut_after: 60  # a big model thinks a while before it answers
```

`/model` shows the resolved wait (`; steer cut: after 60 s (models: qwen)`, `; steer cut: never (hosts.splash)`).

`/queue TEXT` (in a terminal or the web composer) runs TEXT as a turn of its own after the running one: the request
carries `delivery: "queue"`, the input file keeps it, and the worker's drain leaves the file for after the turn. The
Bridge acks `delivery: "queue"` while a turn runs (to an idle session the message is simply the next turn:
`next_step`). A worker whose sidecar doesn't name the `delivery` feature (older than queueing) would steer it, so the
sender refuses it (`409 delivery_unavailable`, "restart it"), and so does a worker that answers the request with a
400 `delivery_unavailable`.
Until its turn starts, a queued message can be taken back: `/unqueue` in an attached terminal, the × on its bubble
in the web ([sessions.md](sessions.md), *Removing a queued message*).

## Server errors

An error status or a server's error event fails the turn with the server's
message (before, a failed llama.cpp `/completion` ended the turn as
`[No response]`). The error names its kind:

| Kind | When | Retried |
|---|---|---|
| connection | reset, timed out, dropped mid-stream; refused | yes (network retry), not mid-stream; refused: no |
| rate limited | HTTP 429 | yes, honouring `Retry-After` |
| credits held | HTTP 402 "… in-flight requests" | yes, after 20s (or `Retry-After`) |
| credits | any other HTTP 402: out of credits; one whose `metadata.reason` is `weight_exceeds_budget` (the request alone is over the key's budget: lower `default.max_tokens`) | no |
| server | HTTP 5xx, llama.cpp's mid-stream `error:` event | 500/502/503/504/529 only |
| auth | HTTP 401/403 | no |
| bad request | other 4xx; a prompt larger than the context window, whatever the status | no |
| protocol | a body the API doesn't promise | no |

An error event (or an error body inside a 200) has no HTTP status of its own: its numeric `error.code` stands for
one, or a Google-style code name (Fireworks: `INVALID_ARGUMENT` 400, `UNAUTHENTICATED` 401, `PERMISSION_DENIED` 403,
`NOT_FOUND` 404, `RESOURCE_EXHAUSTED` 429), else its `error.type` (Anthropic's names; some OpenAI-compatible servers,
OpenAI and Ollama, use some of them: `invalid_request_error` 400, `authentication_error` 401, `billing_error` 402,
`permission_error` 403, `not_found_error` 404, `request_too_large` 413, `rate_limit_error` 429, `api_error` 500,
`timeout_error` 504, `overloaded_error` 529); with neither it counts as a 500.

The turn's prompt and its completed tool calls stay in the session.

## Debug Log File

Every `chi` process (the attached terminal, a `--non-interactive` one-shot,
the background workers, `chi web`) appends tagged records to one log file, so you can see
what happened in a session, what went over the wire and why something
failed, without `--verbose`.

Default path:

- `$XDG_STATE_HOME/samagotchi/samagotchi.log`, i.e.
  `~/.local/state/samagotchi/samagotchi.log` when `XDG_STATE_HOME` is unset
  (next to the sessions and prompt history, never inside the gem)

Configuration (CLI > env > config file, like every other entry):

- `log.file` / `SAMAGOTCHI_LOG_FILE` / `--log-file PATH`: another path. `~`
  and relative paths are expanded against the directory `chi` runs in.
- `log.disable` / `SAMAGOTCHI_LOG_DISABLE=true` / `--log-disable`: no file logging.
- `log.level` / `SAMAGOTCHI_LOG_LEVEL` / `--log-level LEVEL`: `debug`, `info`
  (default), `warn` or `error`.

A worker takes the log settings (file and level) of the `chi` or `chi web`
that started it.

### Format

One record is one line, plus indented payload lines at debug level:

```
2026-09-25T10:11:12.345Z INFO  turn pid=4242 sid=6f1c2a9b tool_call_completed iteration=1 tool=read ms=12 output_chars=5120
2026-09-25T10:11:13.001Z WARN  http pid=4242 sid=6f1c2a9b retry host=openrouter method=POST url=https://openrouter.ai/api/v1/chat/completions model=qwen/qwen3.6 purpose=chat attempt=1 max_retries=5 delay_s=2.0 status=429 error=Samagotchi::LLM::RateLimited msg="…"
2026-09-25T10:11:14.500Z DEBUG model pid=4242 sid=6f1c2a9b response model=qwen3.6 iteration=2
    the model's answer, every line indented by four spaces
```

- time (UTC, milliseconds), level, tag, the process id, the session's first
  8 characters (`sid=`, when the record is about one; `turn_started` has the
  full id as `session=`, the turn's id in the session's analytics as
  `turn_id=` and its message's, the one `turn_enqueued` has, as
  `enqueued_id=`), the event, then `key=value` fields. A value with a
  space, quote or `=` is a JSON string, so a record never spans lines;
  control characters (terminal colours in tool output) are escaped.
- Tags: `turn` (a session's event trail), `http` (model requests),
  `worker`, `bridge`, `web`, `attached`, `idle`, `recap`, `hooks`,
  `plugins`, `guardrails`, `config`, `memory`, `model` (debug dumps), `context` (attached context fetches),
  `peer` (a peer agent's messages, chi peer), `broadcast` (chi broadcast's triage), `toolkit`, `system_one`, `prompt` (a system prompt section left out
  after an error).
- The format is parsed by `Samagotchi::LogLine` (`parse`, `each_record`);
  keep tools that read it on that parser.

What each level adds:

- `error`: crashes (a worker, a bridge connection, the idle scheduler, a
  recap) with the first 20 backtrace frames; failed model requests.
- `warn`: retries (429, 5xx, network), failed turns, hook and guardrail
  problems, config warnings, and a fallback after an error (a prompt section or a
  Bridge reply chi left out, `Degrade`): once per process for each kind, later ones
  at `debug`. Warnings `chi` prints on stderr are logged too,
  with the same text as `msg=`; a worker's (its stderr goes nowhere) now
  only reach the file.
- `info`: turns, generations and tool calls with sizes and times (never the
  text of a prompt, answer or tool output), one line per model request
  (status, time to first token, total), worker start/spawn/stop/idle exit,
  `chi web` start, a hook or a github-pr command that took 1 s or more (`slow_step`, [Hooks](hooks.md#watching-the-stream)),
  what chi changed in the prompt it had already sent and why (`prompt_changed`), and a lost prompt cache with whose
  it is (`cache_miss`; [Reading the numbers](internals/prompt-caching.md#reading-the-numbers)).
  A session that opens slowly in the browser says where the time went, in two records: `show_slow` (chi web took
  500 ms or more to answer: `ms`, of it `snapshot_ms` waiting for the session's worker and `rest_ms` in chi web,
  `bytes` of the answer before compression, `running`) and `open_slow` (the page took 1 s or more from the click to the drawn conversation: `ms`, of it
  `wait_ms` until the answer came, `read_ms` to receive it, `draw_ms` to draw it; `events` replayed for the running
  turn, `sent_bytes` as they went over the connection, compressed or not, `tries`). A long `wait_ms` with no `show_slow` beside it, or a long `read_ms`, is the connection.
  A `tool_call_completed` that didn't end well has `status=error`, `blocked` or `stopped`, the status the session's
  analytics count (a command that exited non-zero is `error`); `error=true` is only for an answer that is an `Error:` text.
- `debug`: payload dumps (each model answer with its thinking, tool calls
  and results, context status), probes and model lists, every web API and
  bridge request.

`-v`/`--verbose` logs at `debug`, in this chi and in a worker it starts
(a worker that was already running keeps its own level, and a one-line note
says so: one `chi web` started may log to another file). The attached
terminal shows the session's records (by `sid`) dim, above the prompt, as
they come; a `--non-interactive` one-shot prints every record to stderr
as well.

### Rotation and secrets

At 5 MB the file moves to `samagotchi.log.1` (one kept) and a new one
starts; every process follows. Request headers and bodies are never
logged; fields named like a credential (`api_key`, `token`, `secret`,
`authorization`, `password`) show `[redacted]`, and URLs lose their user
info and query. Debug dumps can still hold secrets a tool read or was
given (a file's contents, a command line): treat a debug log as sensitive.
`tools/web_fetch` requests are not logged (their own HTTP client).

### Recipes

```sh
tail -f ~/.local/state/samagotchi/samagotchi.log
# one session
grep 'sid=6f1c2a9b' ~/.local/state/samagotchi/samagotchi.log
# model requests only, or warnings and errors
awk '$3 == "http"' ~/.local/state/samagotchi/samagotchi.log
awk '$2 == "WARN" || $2 == "ERROR"' ~/.local/state/samagotchi/samagotchi.log
# the tool calls that failed, were blocked or were stopped
grep -E ' tool_call_completed .* status=(error|blocked|stopped)' ~/.local/state/samagotchi/samagotchi.log
# how long each tool call took
grep ' tool_call_completed ' ~/.local/state/samagotchi/samagotchi.log | grep -o 'tool=[^ ]* ms=[0-9]*'
```

## Images

Images a model gets (see [CLI: Images](cli.md#images)) are converted and
downscaled first; three settings bound them (env `SAMAGOTCHI_IMAGE_*` or
`config.yml`):

```yaml
image:
  max_side: 1568          # long side in px (Claude's standard; ~1.3k tokens for 1280×800)
  max_bytes: 3750000      # larger after downscaling → re-encoded as JPEG
  max_per_request: 20     # older images become placeholder lines, dropped in batches of half this
```

Whether a model can see images is found out before a turn with images is sent. The first of these that answers wins:
a refusal by the provider in this worker, then `vision:` in config.yml, then what the server or the host's model list
says:

- a native llama.cpp host: `/props` must report `modalities.vision` (the server
  runs with `--mmproj`) and a media marker, and the prompt profile must know the
  chat template's image wrapping (qwen36 and gemma4 do);
- an OpenAI-API host: a local llama.cpp's `/props`, else the host's model list
  (OpenRouter's `architecture.input_modalities`); when it doesn't say, the image
  is sent and a refusal is reported.

After a provider refuses images for a model, chi remembers that refusal for the
life of the worker's Engine: later turns for that model send earlier images as
text lines instead of image parts, and a newly supplied image is refused up
front. The note is per model (a served alias follows its current served id).
`/model X`, also when X is the model you are on, forgets X's note: images are
tried again with the next message, and a second refusal brings the note back. A
worker restart forgets it too. Another model's `/model`, a hook's switch and a
host that loads another model by itself forget nothing. `vision: false` is the
lasting way to declare a text-only model.

`vision: true|false` sets it per model or per host, instead of asking the server
or the list:

```yaml
models:
  ornith: { vision: true }
hosts:
  gateway: { url: https://…, api: openai, vision: false }
```

`models:` wins over `hosts:`. `vision: true` skips chi's own check; it doesn't undo
a provider's refusal (use `/model X` for that). On a native host, it
skips only the modalities check: without a media marker the prompt can't carry an image.

## Desktop helper: agents in kitty and tmux

The desktop helper (`chi desktop`) can also paste into agent CLIs (claude,
codex, …) running in [kitty](https://sw.kovidgoyal.net/kitty/) windows or
tmux panes. It lists kitty's only with `kitty.listen_on` set: copy the value of `listen_on` from
your `kitty.conf` as it is (kitty must also have `allow_remote_control` on).
The same two settings let a session's worker find a Claude's window (claude-peer's Show) and open one
(`/claude start`, `/codex start`; the command it runs is the bundle setting `bundles: claude-peer: start_command:`, a
shell line, default `claude`): see [peers.md](peers.md#pairing). Where it opens is the bundle setting `open_in`:

```yaml
bundles:
  claude-peer:
    open_in: pane   # the default: a pane next to this session's chi terminal in kitty, else a background tab
  codex-peer:
    open_in: tab    # always a background tab
```

A chi terminal in kitty marks its own window for this (the kitty user var `chi_session`, set while it is attached;
nothing to configure). Inside tmux it can't, so a start there opens a tab.

```yaml
kitty:
  listen_on: unix:/tmp/kitty.${KITTY_PID}   # as in kitty.conf; unset = no kitty targets
  binary: /Applications/kitty.app/Contents/MacOS/kitty   # the default
  agents: [claude, codex]   # the programs listed; "*" = every window
```

tmux panes (agents started inside tmux, in any terminal) only with
`tmux.enabled` on:

```yaml
tmux:
  enabled: true             # default false
  binary: /opt/homebrew/bin/tmux   # default: the tmux on chi's PATH when the launch file is written
  agents: [claude, codex]   # default as kitty.agents; "*" = every pane
```

The helper reads these from its launch file: after editing them run
`chi desktop refresh` (or `chi update`). The tmux binary and the socket dir
(`$TMUX_TMPDIR/tmux-<uid>`, else `/tmp/tmux-<uid>`) are resolved then and
frozen in it. See [Desktop helper](desktop.md#agents-in-kitty-and-tmux).

## The chi home

With several Rubies on one machine (mise, rbenv, chruby; a project that pins its own), whichever Ruby started chi
used to decide which chi ran: a terminal in a project on Ruby 3.4 woke its session's worker on that Ruby's chi (an
older one, or none), chi web's restart could fall off onto another install, and the macOS helper ran the Ruby of the
shell it was installed from. The **chi home** is the one Ruby, and its gem path, every chi launch boots, whoever
launches it. It is recorded in `~/.config/samagotchi/home.json` (`$XDG_CONFIG_HOME` is honoured):

```json
{
  "ruby": "/Users/me/.local/share/mise/installs/ruby/4.0.7/bin/ruby",
  "gem_home": "/Users/me/.local/share/mise/installs/ruby/4.0.7/lib/ruby/gems/4.0.0",
  "gem_path": "/Users/me/.gem/ruby/4.0.0:/Users/me/.local/share/mise/installs/ruby/4.0.7/lib/ruby/gems/4.0.0",
  "mise": "/opt/homebrew/bin/mise",
  "set_at": "2026-10-29T21:00:00Z",
  "set_by_version": "0.132.0",
  "version": 1
}
```

(`version` is the file's format, `ChiHome::STATE_FORMAT`: a home.json without one is an older chi's, and a newer chi's
keeps its version and the keys this chi doesn't know when the same home is set again.)

- **Setting it.** `chi home set` records the Ruby your `chi` runs on and its gem path (a chruby shell's
  `GEM_HOME`/`GEM_PATH` are part of it: that is where its chi lives); `chi home set --ruby PATH` records another
  Ruby with its own gem dirs. Either needs samagotchi installed there (`gem install samagotchi` with that Ruby
  first). Under `bundle exec`, `chi home set` refuses to record its own Ruby (the bundle's gem path is no home);
  `--ruby` another Ruby still works. Without a home.json, the first `chi bootstrap` or `chi update` records one, once (from an installed chi,
  never under `bundle exec`): of the desktop helper's Ruby (when its newest chi is at least the one running) and the
  Ruby chi runs on, the one with the newer chi. Nothing else ever overwrites it.
  `chi home` shows it; `chi home doctor` checks it (see [CLI](cli.md#commands)).
  After setting, `chi home set` also lists the doctor's warnings that follow from the move
  (e.g. the desktop helper to upgrade, the chi script tools run), each with its fix. When the new home has an older
  chi than the one before, it says so: `chi update` brings it up to date (run from a source checkout, which `chi update` refuses, it
  names the home's own `gem install samagotchi`).
- **What follows it.** Every session worker (whoever starts or wakes it: a terminal, `chi send`, chi web, a
  delegating session, a restart), chi web's restart and its **Update** button, `chi update` (from another Ruby it
  runs the home's `chi update`, and installs into the home's gems with the home's `gem`), `chi bootstrap`'s
  commonmarker install, chi web's "installed; restart" notice and the macOS helper after its next `chi desktop
  install` or `upgrade`. The boot sets the home's gem path inside Ruby (`Gem.paths`), never in an environment
  variable: the commands a session runs (`execute`, tasks, `!cmd`, MCP servers) follow the session's project (its
  `mise env`, [Project env](sessions.md#project-env)), and their `chi` is the home's. How:
  [How chi launches itself](architecture.md#how-chi-launches-itself).
- **No home, or one that can't boot chi** (its Ruby gone after a Ruby upgrade, samagotchi uninstalled there, a
  home.json that isn't JSON): each launch uses the Ruby that starts it, as without a home, and the log says why once
  per process (`home_unusable`, `home_invalid`). After a Ruby upgrade: `gem install samagotchi` with the new Ruby,
  then `chi home set` from it. A source checkout (`bin/chi`, `bundle exec`) never uses the home: a worktree's
  `bin/chi` starts its own code.
- **A home with an older chi than the one launching**: workers still boot the home (the log says so once,
  `home_older_than_spawner`), but chi web's restart runs the newest chi it knows outside the home instead
  (`restart_home_older`): its flags may be ones the older chi doesn't know.
- **A home that still fails at boot** (a broken install): the worker writes one `boot_failed` line to the debug log
  (`log.file`) and exits, rather than leave the spawner waiting; `chi home doctor` reports the newest one, and an
  attach whose worker never starts its Bridge says so ("… did not start its Bridge in time (chi home doctor shows a
  worker that failed to boot)").
- Each machine has its own home (a remote's is that machine's).

### Checking it: chi home doctor

`chi home doctor` prints one row per check, `ok`, `warn` or `fail`, each with what to run; it exits 1 when a row
fails (a launch can't boot what it should), 0 otherwise. Run it in a project folder to check that project too.

| Row | When | What to run |
|---|---|---|
| the home | `fail`: its Ruby is gone (a Ruby upgrade) or has no samagotchi | `gem install samagotchi` with the new Ruby, then `chi home set` from it |
| this chi | `warn`: the chi you ran is another Ruby's, or another version, than the home's (`ok` for a source checkout, which starts its own code) | older than the home's: `gem install samagotchi` with its own Ruby (the row has the command); else `chi home set` to make this one the home, or run the home's |
| the last worker boot | `fail`: the newest worker boot in the debug log since the home was set is a `boot_failed` line (the home's Ruby couldn't load chi), not a worker's `start`; nothing without a log file | `gem install samagotchi` with the home's Ruby (or `chi home set` another), then `chi sessions restart ID` |
| the desktop helper (when installed, and its chi reads this chi's config dir: none with `XDG_CONFIG_HOME` elsewhere) | `fail`: its launch file's Ruby or chi is gone; `warn`: it runs `[ruby, chi]` (installed before the home), boots the home as it was before a `chi home set`, or sets `GEM_HOME`/`GEM_PATH` | `chi desktop install --force` / `chi desktop upgrade` |
| sessions | `warn`: sessions last saved by a newer chi than the home's (their workers run without what it added) | `chi update`, or from a source checkout the home's own `gem install samagotchi` (the row has the command) |
| the tools' `chi` | `warn`: `$XDG_STATE_HOME/samagotchi/bin/chi` boots another chi than the home | the next worker start rewrites it (`chi sessions restart ID` for a running session) |
| this project's Gemfile.lock | `warn`: the nearest Gemfile.lock up to the git root bundles samagotchi (`bundle exec chi` isn't supported) | `bundle remove samagotchi` there; run chi itself |
| mise | `ok` with the mise found; without one, `warn` when `session.project_env: mise` is set explicitly (`ok` for the default) | install mise, or `session.project_env: off` |
| the last worker here | `warn`: the newest worker record for this folder in the debug log is a `project_env` warning (an untrusted mise.toml, a timeout) | `mise trust` there (or fix what it says), then `chi sessions restart ID` |

The rows after the home's first one need a home that can boot chi; the last three are checked with or without one.

**The notice.** An installed chi run by a person at a terminal (stdin and stderr TTYs) on another Ruby, or another
version, than the home's prints one dim line on stderr, at most once a day: `chi 0.131.0 on /x/bin/ruby; the chi home
is /y/bin/ruby (chi 0.132.0) (chi home doctor)`. Never inside a session's tools, for `--json`, `--format json`,
`--non-interactive`, `--version`, `--help`, `chi home`, `chi update` or `chi self`, from a source checkout, or in a
test run (`SAMAGOTCHI_ENV`, `RACK_ENV`, `CI`). The day is stamped in `$XDG_STATE_HOME/samagotchi/home_noticed`.

## Project specific description

If an AGENTS.md file is present in the project root, samagotchi injects its
contents into the system prompt under a "Project specific description:" section.
The project root is the top of the git work tree chi runs in (a linked
worktree's own checkout), or of the folder marked by `chi project init` it runs
in (see [Projects without git](memory.md#projects-without-git)); outside both,
the current directory.

Started in a subdirectory, chi loads the chain: every AGENTS.md from the
project's top down to the current directory, outermost first. The first keeps the
plain header; each further one is headed with its directory, e.g. "Project
specific description for pkg/:". Outside a repository only the current
directory's AGENTS.md is read. Edits are picked up by a new process or a
prompt rebuild (`/model`).

To skip loading AGENTS.md (all of the chain), set `skip_agents_md: true` at the top level of
`config.yml` (env `SAMAGOTCHI_SKIP_AGENTS_MD=true`).

Nested `AGENTS.md` files (in directories the session doesn't run in) are
steered into the conversation on first touch by the `agents-md` bundle
([The agents-md bundle](bundles.md#the-agents-md-bundle)); `skip_agents_md`
disables that steering too.

## Appended prompt files

`append_system_prompt:` (a top-level list) and `chi --append-system-prompt FILE`
(repeatable) put a file's text into the system prompt right after the AGENTS.md
chain and before the memory indexes, in the stable part a prompt cache keeps.
Each file is one section, `Appended from <path>:`, the path relative to the
work tree top when inside it, else with `~`.

- The config list comes first, then the flag's files; a repeat, or a file the
  AGENTS.md chain already holds, is left out, and so is an empty file.
- A config entry: `~` is expanded, and a relative one is looked up in the
  directory chi runs in, so `append_system_prompt: [CLAUDE.md]` loads a
  project's `CLAUDE.md` wherever there is one. A missing entry is skipped
  without a warning. The list is read when the session's engine starts (a new
  process picks up an edit).
- `--append-system-prompt FILE`: relative to the shell's directory. A missing,
  unreadable or non-file `FILE` stops chi (`Error: --append-system-prompt FILE:
  no such file`); above 32,000 chars it warns once (`… is N chars; it is in
  every request`). The files are saved in the session (`appended_prompt_files`),
  so a respawned worker builds the same prompt, and a fork or a continue keeps
  them; a delegate child doesn't. With `--attach` or `--resume` the flag is
  ignored with one line, as `--memory` is; a `--resume ID --non-interactive`
  one-shot adds them for that run only.
- The files' text is read at each prompt build, as AGENTS.md's is: an edit is
  picked up by a new process or a rebuild (`/model`). `/stats` lists the files
  in the prompt on its `prompt files:` line.

## Toolkits

A session's **toolkit** names the tools its prompts declare. The declared tools are the front of every request (the
`tools` field, or the native template's declarations), so a session that declares fewer sends a shorter prompt, and
sessions on the same toolkit share that prefix in a prompt cache.

```yaml
toolkit:
  default: lean        # the sessions you start (unset: lean)
  child: child         # delegate children (unset: child)
  kits:                # your own, on a base
    audit: { base: lean, add: [web_fetch, delegate], remove: [memory_write], description: "Code review and inspection" }
    terse: { base: lean, prompt: "- Be concise in your responses" }
    web: { base: lean, groups: [chrome] }
    coding: { base: lean, groups: [] }
```

A `tools:` kit takes the list instead of a base — a **closed** kit, declared exactly by the list:

```yaml
toolkit:
  kits:
    nano: { tools: [execute, task_wait] }                     # only these (+ forget_outputs under the forget layer)
    nano-lazy: { tools: [execute, task_wait, find_tools, call_tool] }   # these, the rest one call_tool away
```

- **Closed kits.** A kit with `tools:` is closed: its tools are the list, nothing comes from a base (rules 1–6 below).
  Under the `forget` layer a layer's tool (`forget_outputs`) comes with the layer, as today, so `tools: [execute]` with
  `--llm-context forget` declares exactly `execute` and `forget_outputs`. Tools not listed stay out of the kit: not
  declared, not reachable, and never named in a prompt line — a direct call gets the existing "no such tool" answer.
  A new built-in or plugin tool never changes a closed kit; its prompt and declared tools stay the same bytes. A kit on
  a closed base (`base: nano`) is closed too, with `add:`/`remove:` applied to the list. `/toolkit add NAME` still
  declares that one tool (the session's own add); `/toolkit remove` removes one.
- **Rules.**
  1. A kit with `tools:` is closed: its tools are the list, nothing comes from a base.
  2. A closed kit declares nothing it does not list, except a layer's tool (`forget_outputs` under `forget`), which
     comes with its layer as today.
  3. `declare: :always` plugin tools come into a closed kit only when listed (open kits keep "every kit unless removed").
  4. A closed kit reaches nothing it does not declare (no `chi` group, no not-loaded line) — **unless it lists
     `call_tool`**: then every undeclared tool is reachable through `find_tools`/`call_tool` (group `chi`), as on an open
     kit, and the prompt's not-loaded line lists the undeclared tools as for an open kit. Listing `find_tools` without
     `call_tool` is a config warning (`find_tools` is ignored: it can search but not run); `call_tool` alone is fine,
     and `find_tools` comes with it as today.
  5. `groups:` on a closed kit defaults to `[]` (no MCP group); written groups work as today and bring
     `find_tools`/`call_tool` as today.
  6. A kit on a closed base (`base: nano`) is closed too, with `add:`/`remove:` applied to the list.

  A `base:` and a `tools:` in the same kit are refused (the kit is left out, with a warning); a `tools:` that is not a
  list is refused the same way. A name in `tools:` that no tool has warns once at worker start (the kit still loads).
  Strict closed kits keep their not-loaded line and prompt empty; `nano-lazy` keeps the open behaviour's lines, so
  they grow as new tools appear, as an open kit's do.

| toolkit | declares |
|---|---|
| `full` | every built-in and every plugin tool (a bundle's `chi.tool`, such as `claude_send`) |
| `lean` (the default for new sessions) | `execute`, `read`, `write`, `edit`, `memory_read`, `memory_write`, `task_create`, `task_wait`, `task_get`, `task_list`, `task_stop`, `ask_user_question`, `web_fetch`, `context_read` |
| `child` (the default for delegate children) | `lean` plus `send_note`, without `memory_write`, `delegate`, `delegate_result`, `ask_session`, `forward`, `plugin_reload` |
| `coordinator` | `lean` plus `delegate`, `delegate_result`, `list_sessions`, `send_note`, the knowledge bundle's `knowledge_add`, `knowledge_list`, `knowledge_remove`, and the peer bundles' `claude_send` and `codex_send` (declared by the coordinator bundle; a tool whose bundle isn't installed is not declared) |
| `coding` | `child`, with the prompt text `- Be concise in your responses` / `- Show file paths clearly when working with files` (declared by the coordinator bundle, for build and fix children) |

`full` declares `list_projects`, `project_memory` and `forward`. `lean` and `coordinator` leave them reachable through `find_tools` and `call_tool` unless removed; `child` the first two.

- **The defaults.** With nothing set, a new session is on `lean` and a delegate child on `child`. Each request then
  carries about half the tool text of `full`, and the model reaches the other tools with `find_tools` and `call_tool`
  (*Left out*, below). A child can't write memories, start children, ask other sessions, forward to them or switch a plugin. A blank
  value counts as unset. To declare every tool, set `toolkit: {default: full, child: full}` (the two keys are
  separate), or start one session with `chi --toolkit full`. A kit with no `base:` still builds on `full`.
- **Plugin tools** (a bundle's `chi.tool`, such as claude-peer's `claude_send`) follow a kit's list as built-ins do:
  `full` (and every kit on `base: full`, the `kits:` default) declares them, another kit leaves them **reachable**
  (below) unless its `remove:` names them, and `add:` declares one (`peer: { base: lean, add: [claude_send] }`).
  `forget_outputs` is declared in every toolkit under the `forget` layer, unless removed. `plugin_reload` (the
  agent asks for a plugin switch, which you approve on a card: [plugins](plugins.md#loading-and-when-it-fails)) is a
  built-in `full` declares; on `lean` it is reachable in the `chi` group, and `child` removes it. A delegate session
  has no switch on any kit (the tool refuses it): its parent's user switches. A `kits:` entry takes
  `base:` (default `full`), `add:`, `remove:`, `prompt:`, `groups:` and `description:` (any other key, a typo, is ignored with a warning); it can't reuse a built-in's name
  (`full`, `lean`, `child`; `review` is an ordinary name since there is no review kit). A bundle declares its own with `chi.toolkit`
  ([plugins](plugins.md#chitoolkitname-base-nil-add--remove--prompt-nil-groups-nil-description-nil-tools-nil)).
  `description:` is optional classifier input, up to 300 characters; it is not included in the session prompt.
- **`:always` and `:kit` plugin tools.** A bundle may give a tool its own rule (`chi.tool(…, declare:)`,
  [plugins](plugins.md#declare-which-kits-declare-it)). `declare: :always` is declared by **every** kit, `lean`,
  `child` and your `kits:` ones included, unless the kit (or the session: `--no-tool`, `/toolkit remove`) removes it:
  the knowledge bundle's `knowledge_search`, web-search's `web_search`.
  `declare: :kit` is declared only where it is added (a kit's `add:`,
  `--tool`, `/toolkit add`), never by `full` alone: the knowledge bundle's catalog tools, which the `coordinator`
  kit adds. Such a tool isn't "left out" of a kit that doesn't add it: no prompt names it (the not-loaded line,
  `find_tools`' description), so a kit's prompt and declared tools stay as they were; `find_tools` finds it and
  `call_tool` reaches it as `chi/<name>` where the tool index is up (an MCP server, a kit leaving built-ins out), and
  it never brings `find_tools`/`call_tool` into a session that had none. `full` with an add stays its own toolkit
  (`full +knowledge_add`), which declares the add.
- **Memory kits.** A memory named `toolkit_<name>.md` defines kit `<name>` with one fenced YAML block containing
  optional `base:`, `add:`, `remove:`, `groups:` and `tools:` (a closed kit, exactly its list, no base: `base:`
  with `tools:` or a non-list `tools:` is refused with the same warning style as config kits), plus a required
  `description:` (up to 300 characters).
  `prompt:` is refused. A memory kit may use a config or bundle kit as its base. Built-ins cannot be redefined.
  The precedence is built-ins, config, bundles, then memory kits; within memories, project scope wins over system
  scope. Muted memory kits are skipped, and `/toolkit` shows each one's `memory:project` or `memory:system` source.
  Kits are read once per worker, so changes take effect when a new worker starts. See
  [Toolkit memories](memory.md#toolkit-memories) for the format and when to create one.
- **Bundle reloads.** A bundle's `chi.toolkit` declarations are swapped atomically by `/reload NAME` along with
  its tools and prompt sections. Sessions on that bundle's kits ask for confirmation when their resolved tools,
  groups, or prompt text changes; description-only changes do not. A kit whose base no longer resolves is rejected
  and the previous declarations remain active. A session whose saved kit disappears falls back to full tools on its
  next turn with a warning.
- **Audit suggestions.** `toolkit.suggest.mode: audit` asks System 1 which described kit fits an eligible new session's
  prompt, without changing its toolkit or delaying the turn. It offers the configured default as the fallback and
  `undecided` for greetings or check-ins. Only a default-origin session with at least two described candidates is
  asked; chosen or inherited toolkits, delegate children and participant turns are skipped. After
  `undecided`, later owner prompts may be asked again within both defer limits. The default is `off`. System 1's
  host, model and timeout come from `system_one.*`; the suggestion threshold and defer limits are its own
  settings below. Suggestions are
  kept in `toolkit_suggestions.jsonl`; `chi toolkit report` grades them against the session's tool calls. One ask
  runs at a time (a turn that comes while one still runs goes unasked, with an info line), and a kit that doesn't
  resolve (a missing base, a cycle) is left out of the candidates. A worker that exits waits about a second for a
  running ask, so a one-shot `-p --non-interactive` run may end before its suggestion is logged. An empty
  `chi toolkit report` names the first requirement that's missing — `toolkit.suggest.mode` is off, no
  `system_one.host`, or fewer than two described kits besides the default — or stays silent when none is.
- **On mode.** `toolkit.suggest.mode: on` asks the same question on the same eligible turns, but the turn waits for
  the answer before it declares any tool, for at most `system_one.timeout_ms` from the ask's start (it
  starts right after the turn does, so plugin and MCP start-up hide most of it). A described kit picked with
  confidence at or above `toolkit.suggest.threshold` becomes the session's toolkit, saved with `toolkit_origin:
  suggested`, and the turn's first request declares it; the notice reads
  `toolkit: web (suggested, p=0.71) · /toolkit to change`. Anything else (the default, a low-confidence or unknown
  pick, `undecided`, no answer, a failing System 1, which warns once as `[samagotchi:toolkit]`) keeps the default
  kit. No answer in time or none at all says so in a warn notice, `toolkit: lean (no suggestion: System 1 took over
  5000 ms) · /toolkit to change` (or `System 1 gave no answer`), and a timeout logs a `toolkit_suggest_timeout`
  warning: a slow System 1 host wants a larger `system_one.timeout_ms`. A Stop during the wait (or before it, even with the answer in) ends the turn before its first request, and
  nothing switches. After an `undecided`, a later prompt within the defer limits may switch the session; that notice
  says `from this turn`, and that request re-reads the whole prompt (system prompt, tools and conversation, which
  the defer limits keep small) without `/toolkit`'s cache confirmation. `/toolkit` or `ctx.use_toolkit` marks the
  toolkit chosen, and nothing is suggested after that; a `/toolkit` sent during a turn runs after it and replaces
  that turn's suggestion. An idle worker for an eligible session sends one warm-up ask with the real
  question and a stand-in prompt so the server has its prefix cached; its answer is dropped and never logged, and
  the first real ask stops a warm-up still running. Each answered ask's line in `toolkit_suggestions.jsonl` adds
  `did`: `suggested`, `default`, `defer`, `chosen` (the toolkit was no longer the default), `unavailable` (the
  picked kit was gone), `timeout` or `canceled` (written when the late answer arrives; a Stop after a timeout
  doesn't cut it), or `failed` (the turn failed or the switch couldn't be saved); `chi toolkit report` grades
  on-mode lines by what they did.
- **Tool-index groups.** `groups:` selects source groups by name or glob (`chrome`, `db*`; any case, `{a,b}` braces,
  as the guardrails rules' `models:`); for the MCP bundle each group is a server. Anything but a name or a list (a
  map such as `{chrome: true}`) refuses every new session on that kit or on a kit built on it, on every surface (chi,
  `chi send --new`, chi web, `delegate`, a continue or a fork): `toolkit.kits.NAME: groups must be a list of group
  names or globs; fix config.yml to start a session on toolkit KIT`. A session already saved on it keeps running,
  its kit reaching no group (with a `toolkit>` warning) until config.yml is fixed. Selectors are sorted and deduplicated and match the groups declared when plugins load.
  An omitted key inherits the base's selectors; `full` and `lean` (and `child`, which is on `lean`) reach all
  groups, `groups: ["*"]` matches every group, and `groups: []`
  reaches none. A kit whose base doesn't resolve (an unknown name, a cycle) falls back to `full`, which reaches
  every group.
  A selector that matches no group in that load-time snapshot warns once. `find_tools` and `call_tool` are
  declared only when the toolkit reaches a source group or has a reachable tool (a built-in or a plugin tool). Calls naming an unreached
  group are refused before guardrails and do not start its server. The first-run init wait is unchanged: it can
  still block the first turn even when its server's group is unreached; `start: eager` and stale-cache refreshes
  also still start. `/mcp` marks servers outside the current toolkit.
- **A kit's prompt text.** `prompt:` (text, several lines allowed) goes into the system prompt of the sessions on
  that kit, verbatim, with no header: after AGENTS.md and the appended files, before the memory indexes. A kit
  without one inherits its base's (`audit: {base: terse, add: [web_fetch]}` stays concise); `prompt: ""` clears
  it; a session's own `--tool` / `/toolkit add` never touch it. Sessions on the same kit share it in the prompt
  cache; `full` and every kit without a prompt send the bytes they sent before. Keep it to a line or two that
  fits the kit's work (the coordinator bundle's `coding`: be concise): one that isn't text or is over 2000
  characters is left out with a warning, and long text belongs in `append_system_prompt:`. `/toolkit` shows it
  (`prompt: …`), `/stats` its kit and size (`kit prompt:`), the web's 🧰 chip in its tooltip.
- **Saved at creation, definitions resolve at worker start.** A session stores its toolkit as named
  (`"toolkit": {"name": "lean", "add": [], "remove": []}`) when it is created: `toolkit.default`, `toolkit.child`
  for a delegate child (or the kit its `delegate` call names), or `chi --toolkit NAME` / `--tool` / `--no-tool` ([cli](cli.md)). Changing `toolkit.default`
  doesn't move existing sessions, not even when their worker is woken again; a session from before toolkits is on
  `full`. A continue and a fork keep the toolkit name. `/toolkit` shows and changes it. The web's session bar
  shows it as the 🧰 chip after ⚙: `🧰` alone while the session is on `toolkit.default` (its tooltip names the kit,
  "lean (the default)"), `🧰 full` on another kit (`GET /api/sessions/:id`'s `session.toolkit` against
  `session.toolkit_default`, the default as chi web reads it now); it has no picker, `/toolkit` changes it. The kit's tools, prompt
  text and group selectors are part of its definition, not the session file: edits reach a saved name at its next
  worker start.
- **A new web chat: 🧰.** The start page's 🧰 (beside ⚙; a bottom sheet on a phone) picks the new session's toolkit.
  **Auto**, checked by default, sends nothing: the session is on `toolkit.default` with `toolkit_origin: default`, so
  with `toolkit.suggest.mode: on` its first message may switch it to a suggested kit. Auto is listed only when that
  can happen as far as chi web can tell (on mode, a `system_one.host`, two described config kits); bundle
  and memory kits can add candidates it doesn't see. A kit picked is sent as `POST /api/sessions`'s `toolkit` and
  saved as `chosen`: no suggestion, the default kit included (its row says `default`); without Auto, the default's
  row is the one checked and sends nothing. The list holds the built-ins and config kits a new session can start
  on: not `child` or a kit named `undecided`, not a kit whose `groups:` refuses a new session, and not one
  that doesn't resolve in chi web (a base that is a bundle kit); bundle and memory kits load in the worker, so pick
  them with `/toolkit`. The configured default is always listed. A pick closes the list and shows a `tools: lean`
  chip on the row (a dot on 🧰 on a phone); it is for that create only, never remembered.
- **Left out: reachable or removed.** A built-in or plugin tool missing from a kit's base list (`lean` has no
  `delegate` and no `claude_send`; a `kits:` entry on `base: lean` or `child` inherits that) is left out softly: it
  is **reachable**. `find_tools` searches it as group `chi` (`chi/delegate`, `chi/claude_send`, with its
  inputSchema) beside the MCP servers' tools, and `call_tool(tool: "chi/delegate", args: {…})` runs it as `delegate`
  itself, through the usual guardrails, approvals and hooks ([plugins](plugins.md#chitool_sourcecall-acts_as-label-wait-prefix)). A
  tool in a toolkit's `remove:`, a `--no-tool` or a `/toolkit remove` is **removed**: hard, also after an add, and
  call_tool can't reach it (`child` removes `memory_write`, `delegate` and `delegate_result`, so a child on it
  starts no children). To keep a tool away from the model, name it under `remove:`. `find_tools` and `call_tool`
  are declared when a toolkit has a reachable tool or reaches a source group, as the tools stood when the
  session's worker started; `full` with no reachable source declares neither, and removing them there
  (`--no-tool call_tool`) leaves nothing out: no prompt line, no chip. A plugin tool that arrives later
  (`chi.replace_tools`) on a kit that declared neither stays out of reach for that worker, with one warn notice
  (`/toolkit add NAME` declares it).
- **On `api: anthropic`, reachable tools are callable by name.** Every tool `call_tool` reaches (the reachable
  built-ins and plugin tools, tools from reached MCP groups as `mcp_<server>_<tool>`) also goes in the request's tools deferred
  (`defer_loading`: Messages keeps them out of the model's view until something loads them, at a flat ~100 tokens).
  A direct call of one (`list_sessions`, `mcp_fs_read`) runs, under the same guardrails, approvals and rows as
  through `call_tool` (an MCP tool's call is `call_tool`'s). A `find_tools` hit **loads** its matches (up to 5):
  the model then sees their definitions and calls them by name; only the new result is read uncached. Not on
  Fireworks' dialect, nor on `api: openai` or a native host, where such a call gets the `call_tool` route and a hit
  reads as text.
- **The prompt line.** One line after the base prompt names them: `Not declared in this session (toolkit lean): ….
  Search them with find_tools; call one with call_tool.`, then `Removed (toolkit child): memory_write, …. Only the
  user can load one (/toolkit add <name>).` With `find_tools` removed, the first sentence ends `Call one with
  call_tool(tool: "chi/<name>", args: {…}).` instead. With `call_tool` itself removed, nothing is reachable and one
  line names them all: `Not loaded in this session (toolkit lean): …. Only the user can load one (/toolkit add
  <name>).`
- **Calls by name.** A direct call of a reachable tool is refused before the guardrails (no approval card), with
  the route: `Error: delegate isn't declared in this session (toolkit lean); call it with call_tool(tool:
  "chi/delegate", args: {…}) (find_tools gives its inputSchema).` (the parenthesis only while `find_tools` is
  declared). A removed tool's: `Error: memory_write isn't
  loaded in this session (toolkit child) and can't be loaded from here; only the user can (/toolkit add
  memory_write).` An MCP tool in an unreached group gets a toolkit-specific refusal before guardrails; a deferred
  stub for it points to the toolkit instead of suggesting a search. `/toolkit` lists group selectors and the
  change; the web's toolkit chip says its source-group scope in the tooltip.
- **`call_tool` on a declared tool.** `call_tool(tool: "knowledge_search", args: {…})` (or `chi/knowledge_search`)
  with `knowledge_search` declared runs as the direct call, by default: through the same guardrails, approvals and
  hooks as a direct `knowledge_search`, with no `via:` (`called_as: "call_tool"`); its row says "(via call_tool)", live and after a reload. A layer's tool
  (`forget_outputs`) the same. `tools.call_tool_declared: reject` refuses it instead (a layer's tool included, never a
  list of the closest tools): `Error: knowledge_search is declared; call it directly` for a bare name, `Error:
  knowledge_search is declared in this session (toolkit lean); call it directly. Available: …` for `chi/knowledge_search`.
- **Applied at a turn's start.** A change (`/toolkit`, a plugin's `ctx.use_toolkit`) is saved at once and the next
  turn declares it, with its kit's prompt text and group filter; once the session has a model reply, `/toolkit`
  asks first ("Changes that restart the prompt cache"), also when only the group selectors change and the
  declared tools stay the same.
- **A name that doesn't resolve** (a typo, a bundle that was uninstalled) declares every tool for that process,
  with one `toolkit>` warning at the first turn; the saved name stays, so the bundle's return brings it back.
- **Versions.** A toolkit's definition (its tools and its prompt text) can change with chi or a bundle, which
  changes what saved sessions on it send after an upgrade: the next request reads the prompt again once, as a
  tool's schema change does. So can an edit to `toolkit.kits`: a session's worker reads the kits once when it starts, so a running session keeps its
  tools and the edit reaches it at its next worker start (after an idle exit, `chi sessions restart`).
- **Why a session is on its kit: `toolkit_origin`.** The session file records `default` (the configured kit),
  `chosen` (a user-selected kit, `/toolkit` and `ctx.use_toolkit` included), `inherited` (a continue or a fork) or
  `suggested` (`toolkit.suggest.mode: on` switched it). A file from before the field reads as `chosen`, so an old
  default session is never newly suggested a kit; only a `default` session is ever suggested one. A delegate child
  gets the kit its `delegate` call names (`toolkit:`, any kit the parent knows), else `toolkit.child`; a kit its worker
  can't resolve declares every tool.
- **Loads saved in the conversation.** A `find_tools` result on a chat host saves the tools its hit loads as
  `loaded: ["list_sessions", "mcp_fs_read"]` on its `tool_response` entry (wire names: a built-in's, an MCP tool's
  `mcp_<server>_<tool>`), whatever the host: a later turn on `api: anthropic` (after a `/model` switch, a resume) sends
  the load as references, any other host ignores it. A plugin's `ctx.load_tools` leaves a system entry
  `{"role": "system", "kind": "tool_change", "content": "[tools loaded: delegate (bundle)]", "tool_change": {"add":
  ["delegate"], "by": "bundle"}}` after the turn's user message, only on a host that takes tool changes
  (`api: anthropic`; [wire details](internals/anthropic.md#tool-changes-ctxload_tools)). It is never the system head,
  counts as conversation, is hidden in the web and TUI histories and goes to no other wire. Either way the names stay
  deferred for the session's life, across respawns, `--resume` and forks.

## Bundles on demand

```yaml
bundle:
  on_demand: [btw, wiki]    # new sessions start without these
```

A bundle listed here stays installed, and a new session starts without it: its plugin isn't loaded, so its tools,
prompt text, hooks and commands aren't there; its memories are in no prompt and `memory_read` says how to load the
bundle; and chi web shows none of its buttons, panels and chips in that session, and a code block it would draw (a
diagram) as plain code. This keeps the prompt short, and the tool list too, for bundles you use now and then. With
nothing listed every bundle loads, as always. An open page shows the bundle's parts as soon as it is loaded.

To have one in a session:

- `/bundle NAME` in the session loads it, from the next turn on; `/bundle` alone lists what is out. Its command says
  so too: `/btw what was that?` answers `/btw: the bundle btw is out of this session: /bundle btw loads it. Nothing was
  sent.` In chi web that answer has a **Load** button; in a terminal `/bundle btw` is put into the input, ready for
  Enter. Your question goes to nobody, now or after the load: type it again. When the bundle adds a tool or a prompt
  text, chi asks first, because the prompt cache restarts once (as for `/reload`, see
  [Session commands](cli.md#session-commands)). Only you load one, at a terminal or a web tab; an agent can ask you
  with its `plugin_reload` tool.
- `chi --bundle NAME` starts a new session with it (repeatable, a comma list too; `chi send --new`, one-turn runs,
  `chi --remote` and `POST /api/sessions`' `bundles` take it as well). `--set NAME.KEY=VALUE` brings its bundle in too.

A script of yours loads one through chi web with `POST /api/sessions/ID/command` and `{"line": "/bundle NAME"}`, which
starts the session's worker when none runs. It answers `202` with a `command_id`: the line is taken, not done yet, and
waits for a running turn's end. The result is the `command_ran` event with that `command_id` on
`GET /api/sessions/ID/stream`. Its `confirm`, if there is one, is the question about the prompt cache: nothing is loaded
until you post `confirm.line` the same way. Or read `GET /api/sessions/ID/context`: `out_bundles` no longer has the
name once it is loaded.

A loaded bundle stays for the rest of the session, after a worker restart too. There is no way to take it out again:
start a new session.

The list is taken when a session is created and saved in it. An edit of config.yml changes no session there is; a
continue and a fork keep the list of their session; a delegate child is a new session and gets config's, less the bundle its
toolkit comes from (`delegate(toolkit: "coding")` brings coordinator in) and the bundles its `delegate` call names. A
bundle you install later is in every session.

An agent names bundles for a new child with `delegate(task: …, bundles: "mermaid, wiki")`; `chi self plugins` lists
what is out of its own session. There is no card: the bundles are installed, and the child is new.

- A name that isn't installed starts no child. A bundle that is in anyway changes nothing. A follow-up (`session:`)
  takes no `bundles`.
- A bundle chi won't load (its files changed since the install, or it needs a newer chi) gives a `Warning:` line in the
  result, and the child starts without it. A plugin that fails while it loads is reported only in the child.
- On the `child` toolkit a bundle's tools aren't declared: the child finds them with `find_tools`.
- `toolkit:` takes only the kits the parent knows. A kit of a bundle that is out of the parent is refused, also when
  `bundles` names that bundle; load it in the parent first (`/bundle NAME`), and then the kit alone is enough.

Some bundles always load. chi says so in one line at the start and ignores the name:

- guards: a bundle whose manifest has `guard: true` ([docs/plugins.md](plugins.md#a-guard): loop-guard, cost-cap,
  work-cap, slow-commands), a `required: true` plugin or a fail-closed hook;
- participants (what the people you invite see is the bundle's) and mcp (its tools are declared at a session's start);
- a bundle with no plugin (guardrails, model-notes): there is nothing to load later.

A guard from someone else that says none of this in its manifest or code can be left out, and then nothing guards that
session. Ask its author for `guard: true`, and don't list it until then.

Good to know:

- A bundle's guardrail rules stay on while the bundle is out.
- A session you start on an out bundle's toolkit (`chi --toolkit coordinator`, `toolkit.default`) declares every tool
  and says so, naming the bundles that are out: chi can't know whose toolkit it is. Add `--bundle coordinator`, or
  `/bundle coordinator` in the session.
- A bundle upgraded to a guard while it is out stays out of the sessions that run, until a restart or `/bundle NAME`.
- `/skill list`, `/skill show` and the knowledge index read the memory folders, so they still show an out bundle's
  memories (a memory you `--mute` too).
- A peer bundle (claude-peer) that is out takes no messages: the other agent is told that no bundle in that session
  declares the name. Mail that is already there waits until the bundle is loaded.
- A memory of your own with the same name as one of an out bundle's is hidden too, as `--mute` hides both scopes.
- `bundle:` is one letter from `bundles:`, where each bundle's settings are. A wrong key under it gets one warning.

## LLM context: the forget layer

Experimental, off by default. With `forget` in a model's `llm_context.strategy` (next to `stale`), chi offers that
model a tool, `forget_outputs`, to free context by forgetting its own tool outputs. Nothing changes for a model
without it: no ids, no tool, the same prompt.

```yaml
llm_context:
  budget_tokens: 64k          # optional (64000, 64k; 4k to 10M): the [CONTEXT: …] lines count against 64k, not the window
models:
  deepseek-v4.1-flash:
    llm_context_strategy: [stale, forget]
    llm_context_apply: next_request
```

- **Ids.** Every tool output the model sees starts with its id after the tool's name, `[read]` then `[#t41] …`.
  Outputs a session saved before chi gave them ids show none and can't be forgotten.
- **Forgetting.** `forget_outputs(ids: ["t41", "t42"], note: "…")` replaces each output with a stub holding the note
  (`[read] [#t41] (forgotten) …`); the call stays, and the session keeps the outputs. The note is required. Outputs
  one call forgot that follow one another carry the note once: the rest say `(forgotten with t41: see its note)`.
  `keep: ["t42:12-40"]` forgets t42 except those lines, which follow its stub: a read's lines are the file's line
  numbers (a read from `start_line` 120 starts at 120), other outputs count from 1.
- **Refused, per id, with the reason in the result:** an output from the last `llm_context.protect_steps` steps
  before the forget's own (1: the output the model just got); a read of a file edited or written in them, unless the
  forget keeps lines of it; a keep outside the output's lines, of a big file's head/tail preview, or holding all of
  it; an output too small for a stub to free anything; one already stubbed or forgotten; an unknown id, or one whose
  output chi can't pair with its call for sure (it shows no id). The system prompt, user messages, steers and context
  notes have no ids. Your answer to a question of the agent's (`ask_user_question`) stays, and so does a step that holds
  one (`the user's answer to your question: it stays`). An output you dropped, or one of an item you pinned, is refused too (`dropped by the user`,
  `pinned by the user: it stays in your context`).
- **Steps, old answers, the list.** `forget_outputs(steps: ["t52", "t53"], note: "…")` forgets whole steps (a call
  and its outputs): the first keeps its call and carries the note, the others are left out. An old answer's ref from
  the list (`ids: ["#31:9c1e"]`) forgets that answer (never the newest one, never your messages: `your last answer:
  it stays`, `not yours: …`). `list: true` answers the model's context as rows (ref, kind, turn, age, size, tail,
  state; at most 30, the biggest first; `list: "turn:7"` one turn), never their texts; `dry_run: true` says what a
  call would do. One call is one edit with an id (`b3f9a`), which `restore` takes too. A forget never
  asks you, however big: you see its row, and `/edits restore ID` undoes it. A participant's turn can't
  forget anything ([guardrails.md](guardrails.md#the-agents-forget-never-asks)).
- **Pins.** `/working-set pin KEY…` (or the web list's `pin`, shown under forget only) keeps an item from the model's
  forget: every read of it, those to come too, until `/working-set unpin KEY…` (see [cli.md](cli.md#the-working-set)).
  It sends nothing different, so the prompt cache holds. The pins are the session's own (`working_set_pins` in the
  session file): a respawned worker, a continue and a fork keep them, across a strategy switch too; a delegate child
  starts without. Stale stubs still apply to a pinned file's superseded reads (its newer read is sent).
- **When stubs reach the prompt** follows `llm_context.apply`, as `stale`'s do: the result says
  `applied, the next request sends the stubs (frees …)` or `staged until the turn ends` (never the second under
  `hard_edge`: a model's forget goes in at once there). In the top context
  bucket (the last `context.status_thresholds` step, 80% by default) with `llm_context.apply: payoff`, a batch of
  stale stubs alone applies only when it frees at least a tenth of the tail it makes the server read again (a tiny
  trim is not worth a full re-read); a batch with a forget in it, the model's or yours, always applies, and at/over
  95% of the window itself everything applies anyway. Below the top bucket the batch applies when it frees at least
  the whole tail. With `llm_context.apply: hard_edge`, a batch waits until the prompt about to be sent is at/over 95%
  of the window, where everything goes in. At/over 95% of a smaller `llm_context.budget_tokens` a batch of stale
  stubs alone still waits until it frees that tenth (a budget is a soft limit a session can stay over, and each tiny
  trim would cost a near-full re-read); one with a forget in it goes in whole. A model forget takes the whole staged
  queue with it at any time, and nothing goes in at turn end. With `context.status` off there is no estimate, so
  `hard_edge` acts as `payoff` and says so once. A request the host refuses as too long applies everything staged and
  is asked once more. After a turn fails on a context overflow, or a full window cuts a reply short, each request applies everything staged, under every rule, until one succeeds.
- **Restore.** `forget_outputs(restore: ["t45"])` brings a forgotten output back with the next request, whatever
  `llm_context.apply` says (the model wants the text now; the result says what the server reads again); a non-read
  stub says `[restore: t45]`. A read whose stub was sent isn't restored (read the file again: it may have changed); one
  still staged is.
- **The description** carries the note contract (facts carried forward, quoted, marked VERIFIED or UNVERIFIED; what
  was ruled out, with the reason and "do not retry"; the commands tried; a NEXT line), the cost of an edit (the
  server reads everything after it again: forget in one batch, older outputs first) and `llm_context.policy`.
- **Offers.** Under `forget` the `[CONTEXT: …]` line becomes a readout, `~52k/64k tokens in use`, and offers the tool
  in tiers, never "forget now": the readout alone in the lower guided buckets; "finish the unit of work in flight,
  then tidy once" in the bucket under the top; "compact settled outputs now: keep what you'll still edit against;
  don't wipe" in the top bucket or over `llm_context.budget_tokens`. They come at a turn's first request (the turn
  before it answered); mid-turn only the top tier offers. Over the budget the compact offer comes every turn.
- `/stats` counts the re-prefilled tokens each applied batch costs; `script/llm_context_bench.rb --strategy
  forget_outputs` replays the offer on stored sessions (docs/internals/llm-context-bench.md).

## LLM context: chi's own cut

When a long turn fills the model's context window, chi shortens old tool outputs by itself and the turn goes on.
Without it the turn would fail and its work would be lost. On by default; no model has to do anything for it.

```yaml
llm_context:
  cut: window       # the default; budget, or off
```

- **When.** `window`: before a request that would not leave the answer its room in the model's window (20 % of the
  window, at most 32,768 tokens), and after a request the server refused as too long. `budget`: at
  `llm_context.budget_tokens` too, if one is set; the window's cut stays. `off`: never; a turn that outgrows the
  window fails and is rolled back. A budget alone only warns.
- **Unknown window.** When neither the server nor your config says how big the window is, chi doesn't guess: it cuts
  after the server's refusal. Set `window_tokens` to save that one refused request.
- **What goes.** Old tool outputs of 400 characters or more. In place of each, the model reads a short pointer that says the text
  is gone and where to read it again: a `read`'s own file, or for other tools a file in the session's
  `tool_output/cut/` folder with the whole text. A command's output keeps its last lines. One line at the end of the
  conversation tells the model that it can't see those texts any more; that line stays in the conversation.
- **What stays whole.** Your messages, the model's answers and its calls; the newest steps (at least 5, more when
  they are small); outputs of `memory_read` and `find_tools`, your answers to questions, pinned items, pictures, an
  output that names a task still running, and reads of files edited in the last `llm_context.protect_steps` steps.
- **Rare and large.** After a cut the server reads everything from the first shortened output again. So a cut that
  would free less than 20 % of the limit is not made: the request goes out as it is. Only after a refusal chi also
  takes less, and keeps only the last step whole.
- **Why it isn't done earlier.** In chi's tests a model sometimes stated false details of a text it could no longer
  see. While everything fits, a cut brings that risk and little gain.
- **For one session.** `/llm-context budget 200k cut budget` cuts at 200,000 tokens in this session, for example a
  long-running one that should stay small. Turned on when the context is already over the budget, the next turn starts
  with a cut. A very small budget makes a session slower: each cut makes the server read the rest again.
- **Taking it back.** `/edits` lists a cut as one edit; `/edits restore ID` (or Restore in the page) sends all its
  outputs whole again. If the context is still over the limit, the next request cuts them again: set `/llm-context cut
  window` or a larger budget first. Your page and the session file always keep the originals.

## LLM context: what you see (✂)

Every edit is shown; the session keeps the originals.

- **A ✂ row** for each batch of stubs that reaches the prompt (`stale`'s, a `forget_outputs` call's, or the ones
  staged until a turn's end), in the step it came in, in the web and the terminal alike:
  `✂ forgot 2 outputs, stubbed 1 stale read · frees ~4.1k tokens (paid off)`. It says why it went now (`paid off`,
  `the context is nearly full`, `at turn end`, `at the hard edge`, `after a context overflow`; nothing under
  `next_request`) and how many stubs stay staged. chi's own cut is one row with its reason:
  `✂ chi shortened 109 old outputs · frees ~126.0k tokens (the context window was full)`, or
  `(the budget of 200k was reached)`, or `(after a context overflow)`. In the
  web, the row's hover lists each output (its id, tool and path or command; of a cut only their count), a stale
  stub's reason, a forget's note once with the lines it keeps, the tokens it frees and the tail the server reads again. A batch held back, the warm-up's
  own copy and a restore show no row (the `forget_outputs` row says what a restore did). A reload puts the rows back
  where they were (`cards.json`, its own cap of 20, apart from hook notices).
- **A ✂ mark** on a tool row after a reload, above its output, when the model is sent a stub for it:
  `✂ stubbed: superseded by a later read · ~1.0k tokens`, `✂ forgotten: <note>`, `✂ forgotten with t41` (the
  other outputs of the call whose row carries the note), `✂ forget staged`, and `· lines 12-40 kept`.
  The running turn's rows get theirs on the next reload.
- Tokens are estimates (chars/4), hence the `~`.

## LLM context: a session's own strategy

A session can set its own `llm_context` strategy, apply rule, budget and cut, which come before the model's, its host's
and the global ones (resolution: the session, `models.<key>`, `hosts.<name>`, then `llm_context.*`; each value on
its own). The first target is a long session such as a day-long coordinator, where `stale` pays off across many turns.

- **Set it** at start with `chi --llm-context stale,forget --llm-context-apply turn_end --llm-context-budget 64k`
  (and `--llm-context-cut budget`; the same flags on `chi send --new`), in the session with
  `/llm-context strategy … apply … budget … cut …`
  (docs/cli.md, "Session commands"), or from the Context row of the web's ⚙ panel in the session bar.
- **A new web chat:** the start page's ⚙ panel (beside the model picker; a bottom sheet on a phone) holds the new
  session's rarely used settings, each a row of segments that applies at once: **Thinking** and **Context** (the
  strategy; **Apply, budget and cut ▸** opens the other three fields, with their own Set), the first segment following the
  picked model (`default (high)`). A row the picked model
  has no values for is hidden. What is set shows on the row as an accent chip (`think high`, `ctx stale`)
  that opens the panel; on a phone ⚙ carries a dot and its label names them. The create sends
  the context choice as `POST /api/sessions`'s `llm_context` (`{"strategy": "stale,forget", "apply": "turn_end",
  "budget": "64k", "cut": "budget"}`, each a word as `/llm-context` takes it, `default` for unset; anything else answers
  `400 invalid_llm_context` and starts nothing), so the session file holds it before the first turn runs. Nothing
  is remembered: the choices reset after a create, on a reload and when you open a session (a failed create keeps
  them); a choice made before picking a model without that row stays (its chip says it is sent anyway), and nothing
  set sends nothing (the model's values apply).
- **Values:** `none` and a budget of `off` are values the session sets on purpose (they win over the model's);
  `default` (or `/llm-context reset` for all four) unsets one, back to following the model. A budget is 4k to
  10M tokens (`4000`–`10000000`, or `4k`–`10000k`). A cut is `window`, `budget` or `off`; `budget` with no budget
  set works as `window`, and `/llm-context` says so. The layers are kept in chi's order (`stale`, then `forget`).
  A value in the session file chi can't read (an unknown layer) follows the model and is saved back as written.
- **Kept:** in the session file (`llm_context`), so `--resume` and a respawned worker keep it; a plugin's fork
  copies its parent's; a delegate child starts without one (it follows its own model).
- **When it applies:** from the next turn's start; a running turn keeps the strategy it started with. The command
  runs between turns, like `/model`.
- **Switching on `stale`:** the reads the conversation already holds that a later read superseded go in as one
  batch under the session's apply rule (`next_request`: the next request; `turn_end`: the end of the next turn;
  `payoff`: as for any batch; `hard_edge`: at a request once the prompt about to be sent reaches 95% of the
  window, or of a smaller budget when the batch frees enough to pay for the re-read, never at the turn's end; with
  `context.status` off, as `payoff`). `/llm-context` says how many.
- **Switching `forget` on or off** changes the tool list (`forget_outputs`), the ids on outputs and the system
  prompt: the next request re-reads the whole prompt once (a full cache break). Turned off, its past `forget_outputs` calls
  and their results stay in the history.
- **Switching a layer off:** its stubs go out whole again from the next request (a cache break from the first). The
  session keeps the originals and the edits, so turning the layer back on brings the same stubs back.
- **Asks first:** once the session has a model reply, `/llm-context` from a web tab or a TUI asks before the two that
  break the cache now: `forget` on or off, and a layer with applied stubs turned off (the reply names the
  `/llm-context … --yes` line; "Changes that restart the prompt cache"). Turning `stale` on, the apply rule, the
  budget and the cut don't ask: they only decide when a batch goes in, and each batch's break comes as designed (`next_request`
  with staged edits pending moves a break the old rule makes by the end of the next turn anyway). Switching from
  `hard_edge` to another rule leaves the held backlog to that rule, with no question: it goes in as one cache break at
  the next request, or by the end of the next turn (`payoff` may hold it until then, `turn_end` does). The chip's Set and
  `--llm-context` on an attached or resumed session send `--yes`.
- **Where to see it:** `/llm-context` (each value and where it came from: `session`, `models: <key>`,
  `hosts.<name>`, `llm_context.*`), `/stats` (`llm context:`), the turn log (an `llm_context` record per
  turn that runs a layer or whose session set its strategy) and the web's chip. A woken worker's status line counts
  its saved context against the session's budget.

### A recipe for long sessions on frontier models

For a long session on a frontier model (Claude Opus class), turn on both layers with a budget:
`chi --llm-context stale,forget --llm-context-budget 80k` (the same with `/llm-context` in a running session,
or the web's Context row). It stays opt-in: nothing changes by default.

- **Why a budget:** on a 1M-token window the context status offers never come without one; the budget is what
  the `[CONTEXT: …]` lines count against.
- **Which budget:** it depends on the task, so a range, not a rule. chi's evals used 55k on a medium task and
  80k–115k on a long one (115k was never reached in one run, so no offer came). For very long-horizon work,
  stay at most around 300k.
- **What to expect** (chi's own Opus 5.5 evals, N=3–5, mechanical grading): peak context about halved, the same
  score, cost about the same. Cost stays flat because each forget makes the server write its prompt cache again
  from the edit point, so the cache reads saved are paid back in cache writes; it pays off only on longer tasks.
  The gain is room below the context limit, not money.
- **Models:** smaller models (Sonnet class and below) did worse with a stripped-down harness, in the FreeHand
  paper and in chi's earlier tests; the recipe is for frontier models. Local models: a later look (there prefill
  time, not a token price, is the cost).

## The candidate judge

`context.candidates.mode: audit` asks System 1 whether a session's work is about each candidate a bundle proposed
(see [The judge](context.md#the-judge)); `on` also acts on the answer: attaches at `threshold`, a card from
`offer_threshold` ([On mode](context.md#on-mode)). It uses `system_one.host` and `.model`, but its own mode: System
1's `mode` (approvals) can stay `off`. Jev, the hosted judgment model, is served through OpenRouter
(`/api/v1/systemone`), so OpenRouter can be the System 1 host:

```yaml
hosts:
  openrouter:
    url: https://openrouter.ai/api/v1
    api: openai
    api_key_env: OPENROUTER_API_KEY
system_one:
  host: openrouter
  model: typesafe/jev-1.14
context:
  candidates:
    mode: audit
```

The asks run beside the turn, on any host: they cost the session's cached prompt nothing on the model's own Splash
either (see [prompt caching](internals/prompt-caching.md)).


## Bundles' judgments

A bundle can declare its own cheap System 1 questions ([Judgments](plugins.md#judgments-chijudgment-and-ctxjudge)). Each is off until
you set its mode under its full name, `<bundle>.<name>`, in `system_one.judgments`:

```yaml
system_one:
  host: splash
  judgments:
    check-in.progress:
      mode: audit            # off (the default) | audit | on
      host: openrouter       # optional, this judgment alone; else system_one.host
      model: typesafe/jev-1.14  # optional, this judgment alone; else system_one.model, or on a host of its own that host's first model
```

A name no loaded bundle declares gets a notice at the session's first turn. Core's judgments (`approvals.*`, `context.*`, `guardrails.*`,
`toolkit.*`) take no settings here and warn if named: one judge, `system_one.model`, does all of core's.
A bundle's judgments on a hosted host aren't under any cost cap: they stay out of the session's spend, as all of System 1's do.

## Opening files from chi web

In `chi web`, a file tool's row (read, edit, write) and the lines of its diff are refs to that file. They look like
text until hovered (the title gets a dotted underline and `↗`, a diff line an accent bar and `↗ N`); a click opens the
file in your editor: a row's title at the lines it read or edited (an edit without a range at its first changed
line, a write at line 1), a diff line at its line, a hunk header at the hunk's start. A drag that selects text isn't
a click. `web.editor` picks what opens:

```yaml
web:
  editor: vscode     # or vscode-insiders, cursor, zed, none
  # editor: "idea://open?file={path}&line={line}"   # a template of your own
```

- A preset, or a URL template with `{path}` (the absolute path, each segment URL-encoded, the slashes kept) and an
  optional `{line}` (1 when there is none). A value that is neither a preset nor has `{path}` logs a warning and
  counts as `none`. A change needs a `chi web` restart.
- A template that puts `{path}` in a query (`?file={path}`) gets the path's slashes unencoded; editors accept that.
- The first click asks twice, once each: the browser asks to open the editor's links (choose "always allow"; Safari
  and Chrome ask per origin, so another `chi web` port asks again), and VS Code asks to allow opening local files.
- It opens the file as it is now, not the agent's copy: after later edits a diff line's number can point elsewhere,
  and a file in a worktree that was removed won't open. The row's diff and output are what the agent saw.
- Only a viewer on this machine opens the editor: a loopback request, or this machine on its own LAN address
  (`web.host: lan`, the LAN URL or its QR code opened here; with `web.host: lan` the loopback page needs the token
  too: open the `Local:` link chi web prints). A phone gets the targets that need no editor (an
  answer's ref shows its row in the turn; see the refs in [sessions.md](sessions.md)); a row's title stays plain
  text there. An SSH tunnel or a local reverse proxy (`tailscale serve`) looks like loopback unless `web.public_url`
  is set (then a request through it is never this machine's viewer), so without it a remote viewer behind one gets an
  editor target that can't open.
- `GET /api/sessions/:id` (and its `?tail=1`) carries `capabilities.editor` (true for such a viewer) and
  `editor_url`, the template (null otherwise).

## Behind an auth proxy

Experimental. `chi web` binds 127.0.0.1 only; to use it from elsewhere over https, put it behind a proxy that does TLS
and, usually, a sign-in (oauth2-proxy, nginx `auth_request`, Caddy `forward_auth`, Cloudflare Access, Tailscale
Serve; a work pod forwarding `https://<port>.<pod>.<domain>` through oauth2-proxy) and tell chi web its public URL.
The proxy must run **on the same machine** as chi web: only a request from a loopback peer (127.0.0.0/8, ::1) counts
as one through the proxy, with its identity header. A proxy on another host, reaching chi web on its LAN address
(`web.host: lan`), isn't supported: its requests are LAN requests (the LAN token; a link bound to an account refused),
since any LAN device could send the same headers.

```yaml
web:
  public_url: https://4567.pod.example.com     # the https origin people open: no path
  proxy:
    identity_header: X-Forwarded-Email         # optional: the header the proxy puts the signed-in email in
    owner: me@example.com                      # optional, needs identity_header: you, as that header says it
```

What changes once `web.public_url` is set:

- **Every request needs the access token**, this machine's too (`$XDG_STATE_HOME/samagotchi/web-token`, made at
  start; `chi web --new-token` replaces it). A proxy that adds no header and rewrites Host (nginx's `proxy_pass` with
  its defaults) would otherwise look like this machine. On this machine the page opens through the proxy too: a
  request that didn't come through it takes the token only as `Authorization: Bearer` (no cookie: a cookie for
  127.0.0.1 would go to every server on any local port; a phone on the LAN, with `web.host: lan`, keeps its LAN link
  and cookie). A browser on this machine that opens the port directly gets a 401 page with no paste box: it links
  `web.public_url`, the address to open instead. chi's own probe of the port (a second `chi web`, `chi share`,
  `chi update`) sends no token; chi web answers it the few fields it checks. Links and the start line come from this
  machine's config, never from whatever answers on the port.
- **A request through the proxy** (it carries `X-Forwarded-For`, `Forwarded`, `X-Real-IP`, a known identity header,
  or the public Host) is the owner only with the token **and**, when `web.proxy.identity_header` is set, that header
  being exactly `web.proxy.owner` (any case). A repeated, comma-separated or empty value, or the header sent under a
  second spelling (`X_Forwarded_Email` next to `X-Forwarded-Email`), is refused (401, the reason in the answer's
  detail). With `identity_header` unset the token alone decides: that works behind any proxy. `owner` without
  `identity_header` stops `chi web` from starting.
- Through the proxy the cookie is `__Host-chi_token` (Secure, Path=/, no Domain: other host names under the domain,
  such as a pod's other ports `https://<port>.<pod>…`, don't get it; the LAN's `chi_token` is separate). Cookies aren't
  scoped by port: another server on the **same host name** and a different port does get it, so give chi web a host
  name of its own, or port 443. Through the proxy a `?token=` page isn't traded (it would ride the sign-in redirect,
  and a crafted link could swap your session): a link's one-time code and the 401 page's paste box do it, the paste
  box's redirect going to the public URL (never to a client-sent `X-Forwarded-Host`). The page accepts `POST`s from the public `https://` origin only (a sibling port on the same
  domain, or `http://`, is refused). No page of chi web's may be framed by another (`X-Frame-Options: DENY`,
  `frame-ancestors 'none'`, in every mode), and frames inside its pages can't navigate (`frame-src 'none'`).
- Links carry a **one-time code** in the fragment, never a token: `chi web` prints `Proxied: https://…/#code=chc_…`
  (the owner's: once, within 10 minutes; `chi web` again prints a new one), and a participant's link (`chi share`,
  the Invite dialog) is `https://<public url>/#code=chc_…&s=ID` (once, until the grant expires). A fragment isn't sent
  to the proxy, but it outlives the sign-in's redirects: the sign-in page sits at that URL (its scripts can read it)
  and it stays in the browser's history, which is why it holds a code that works once. The page trades the code for
  the cookie (`POST /api/token`) and drops it from the URL; a page that already has a session asks first, since the
  trade replaces it. An owner's code (or an unbound participant's) presented with the wrong identity is used up and
  gives nothing, so whoever already holds a link can spend it (`chi web` again, or a new invite, makes another); a
  link bound to one account ([Inviting colleagues](#inviting-colleagues)) is refused to anyone else and keeps its code. The 401 page's paste box posts the token in
  the request's body, never in the URL.
- When the proxy's sign-in or chi's token ends, the page says so: it reloads once (the proxy's sign-in brings you
  back), and within a minute of that shows "Signed out … Reload" instead of a list that quietly stopped updating. Its
  API calls ask for JSON, so oauth2-proxy answers an ended sign-in with 401 instead of a redirect.
- A session's Bridge (its worker's own port) answers only a request that names its secret, which only chi's own
  clients on this machine read (from the worker's 0600 `bridge.json`): a proxy or tunnel that forwards every local
  port reaches the port but gets 403. It also refuses a request that carries a proxy header such as
  `X-Forwarded-For` or `Forwarded` (403 `proxied`).
- `chi --remote` to a chi web behind a sign-in proxy isn't supported yet.
  SSH to that machine works instead: forward its port and add it as a remote
  ([Through an SSH tunnel](cli.md#through-an-ssh-tunnel)).

Which header to trust: only one the proxy **sets** on every signed-in request **and replaces** when a client sends
it. Check before setting `identity_header`: run an echo on a free port behind the same proxy (`python3 -c` with
`http.server`, or any header-echo server), open it signed in, and send your own copies (`curl -H 'X-Forwarded-Email:
evil@x' -H 'X_Forwarded_Email: evil@x' …` with your sign-in cookie): the header you trust must come back with your
email only. chi warns once in its log when a proxied request carries a known identity header but not the configured
one.

| Setup | `identity_header` | Notes |
|---|---|---|
| oauth2-proxy (`--pass-user-headers`) | `X-Forwarded-Email` | Replaced, spelling variants dropped; `X-Forwarded-For` always added. **Not** `X-Auth-Request-Email`: oauth2-proxy puts that on its *response*, a client's copy reaches chi untouched. Checked against oauth2-proxy 7.15.5. |
| nginx `auth_request` + oauth2-proxy (`--set-xauthrequest`) | `X-Auth-Request-Email` | Only as nginx sets it from the auth reply (`auth_request_set $email $upstream_http_x_auth_request_email; proxy_set_header X-Auth-Request-Email $email;`), which replaces a client's copy; nginx drops underscore spellings by default. Checked with nginx 1.27. |
| Caddy `forward_auth` (`copy_headers X-Auth-Request-Email`) | the copied header | Replaced from the auth reply; Caddy passes an underscore spelling through, which chi refuses. Checked with Caddy 2.8. |
| Cloudflare Access | `Cf-Access-Authenticated-User-Email` | Not checked yet: verify with an echo. chi trusts the header only; it doesn't validate the `Cf-Access-Jwt-Assertion` token. |
| Tailscale Serve | `Tailscale-User-Login` | Replaced, not appended (`Tailscale-User-Name`, `X-Forwarded-For`, `X-Forwarded-Host` too); `X-Forwarded-For` = the requesting device's tailnet IP, Host = the public name. Tailnet only. Checked with Tailscale 1.104.2 (macOS). Not checked: Funnel and tagged-device requests; never use Funnel. See [Tailscale Serve](#tailscale-serve-your-tailnet). |
| Authelia, Authentik (behind nginx, Caddy, Traefik) | `Remote-Email` (Authelia), `X-Authentik-Email` (Authentik) | Not checked yet; only as the front proxy copies it from the auth reply (the nginx and Caddy rows). |
| A TLS proxy with no sign-in (nginx, Caddy, an SSH tunnel) | leave unset | The token alone decides. |

Keep the state dir (`web-token`, the grants) out of any folder others can read, such as a team's shared folder.

### Inviting colleagues

Behind a proxy whose sign-in lets colleagues in (a work pod behind Okta and oauth2-proxy, a tailnet you share), give
each participant a link bound to their account:

```sh
chi share 3f9a1c2e --name Alex --identity alex@corp.example
# p_7c01d2aa  Alex (participant) · session 3f9a1c2e · expires … · cap $2.00 · bound to alex@corp.example
# https://4567.pod.example.com/#code=chc_…&s=3f9a1c2e-…
```

- It needs `web.proxy.identity_header` (or `chi web --tunnel tailscale`): the link opens only through the proxy,
  signed in as that email (any case). Opened by someone else (forwarded, pasted in the wrong chat), on the LAN or on
  this machine, it says "This link is for another account …", and its one-time code stays: Alex can still open
  it. The refusal is in the session's participants audit with the identity that tried. Without an identity header
  `--identity` is refused: the link could never open.
- Run only chi 0.109 or newer on the same state dir: an older chi rewriting the grants store drops the binding and
  makes every bound link open for anyone the proxy lets in.
- An unbound link there opens for anyone the proxy lets in who has it; `chi share` warns when you make one. The web's
  Invite has an email field behind such a proxy (the name defaults to the email's first part).
- The identity is what the trusted header carries: the work email through Okta, the Tailscale login (`alex@github`)
  through Tailscale Serve. Bind to the one your proxy sends. A tagged Tailscale device has no user login, so a bound
  link refuses it.
- The header is the proxy's word only for requests from this machine (the proxy is local; a LAN device's copy is
  ignored): any program on this machine that reaches chi web's port directly can send it too. On a machine or pod only you use, that is you already; on a host
  other users share, a bound link's identity isn't a boundary against them.

### Tailscale Serve (your tailnet)

chi web on your phone away from the home Wi-Fi: [Tailscale](https://tailscale.com) Serve gives this Mac an https
name on your tailnet, `https://<machine>.<tailnet>.ts.net`, with a real certificate, and tells chi web who is asking
(your Tailscale login, next to chi's token). Only devices on your tailnet reach it: with Tailscale off on the phone the
name doesn't load. By hand, on the Mac that runs chi web (or steps 1–2, then
[`chi web --tunnel tailscale`](#chi-web---tunnel-tailscale) does 3–5 for one run):

1. Install Tailscale on the Mac and the phone and sign both in with the same login. **Rename the machines first**
   (admin console → Machines): HTTPS certificates go into the public Certificate Transparency log, so the
   `<machine>.<tailnet>.ts.net` name is public once a certificate is issued, and a later rename puts a new name there.
2. Turn on HTTPS certificates (admin console → DNS; they need MagicDNS on).
3. Serve chi web's port on the tailnet, never on the internet:

   ```sh
   tailscale serve --bg 4567
   ```

   On macOS the app's CLI is `/Applications/Tailscale.app/Contents/MacOS/Tailscale` unless you installed `tailscale`
   on your PATH. `tailscale serve status` shows what it serves; `tailscale serve --https=443 off` turns it off. Turn
   it off when you stop using it: while it is on, whatever listens on 127.0.0.1:4567 is reachable from your tailnet.
4. Tell chi web its public name and whose login is the owner (config.yml; `chi web` reads it at start):

   ```yaml
   web:
     public_url: https://chi-host.example-tailnet.ts.net
     proxy:
       identity_header: Tailscale-User-Login
       owner: owner@example.com      # your Tailscale login
   ```

   Your login: `tailscale whois <the phone's 100.x IP>` (the User block), or `tailscale status --json`
   (`User["<Self.UserID>"].LoginName`), or start without `owner` and read it off the 401 page's detail ("owner token
   with identity …"). A login made with Sign in with Apple is a private-relay address (`…@privaterelay.appleid.com`):
   it is stable, use it as it is. Every device signed in with that login (the phone, a laptop, an iPad) is the owner,
   each with the token too.
5. `chi web` prints `Proxied: https://chi-host.example-tailnet.ts.net/#code=chc_…`; open that link on the phone (copy,
   AirDrop or type it). The code works once, within 10 minutes (`chi web` again prints a new one); the phone then
   keeps the `__Host-chi_token` cookie.

A phone Shortcut talks to the same address with the token ([thin clients](thin-clients.md)); set `web.ask_dir` so its
new sessions need no folder ([A new session in one call](thin-clients.md#a-new-session-in-one-call)).

#### `chi web --tunnel tailscale`

Steps 3–5 in one command, after steps 1–2 (Tailscale signed in, HTTPS certificates on):

```sh
chi web --tunnel tailscale
```

```
Chi Web on http://127.0.0.1:4567/ (public: …)
Proxied: https://chi-host.example-tailnet.ts.net/#code=chc_…   ← opens chi web as you once, within 10 minutes (…)
         (owner owner@example.com by Tailscale-User-Login, and the token; …)
         via Tailscale Serve (tailnet only), owner owner@example.com (this machine's Tailscale login)
Tailnet Lock is off: a device Tailscale's servers add to your tailnet could reach this page; tailscale lock init turns it on (…)
<the link's QR code>
```

- It checks before it changes anything: Tailscale is connected, this machine has its `ts.net` name and a certificate
  for it, and what Serve already has on port 443. Nothing there: once chi web has bound its port (so Serve never
  forwards your tailnet to another program that took the port first), it runs
  `tailscale serve --bg --https=443 http://127.0.0.1:<port>`, then prints its lines. Exactly that one handler for this port (a leftover of an
  earlier run killed hard, or step 3 done by hand): it adopts it. Anything else on 443 (another port, other paths, TCP
  forwarding, Funnel) is refused and left alone. Serve's other ports are never touched.
- The owner is `web.proxy.owner` if config.yml has it, else this machine's own Tailscale login (a tagged machine has
  none: set `web.proxy.owner`). `public_url` and `identity_header` are the tunnel's for this run, never written to
  config.yml: a `web.public_url` or `web.proxy.identity_header` that says otherwise (in config.yml or the environment)
  is refused, so a config from step 4 with this machine's name works as it is.
- On exit (Ctrl-C, a kill, closing the terminal) it runs `tailscale serve --https=443 off`, but only while 443 still
  serves exactly what it set; if you changed 443 meanwhile it leaves it and says so. A Ctrl-C while it turns Serve on
  or off waits for that command (at most 15 s each) and the teardown still runs; a teardown that fails is one warning
  line. Killed hard (`kill -9`, a power
  loss) the serve stays on: Serve answers 502 for the name while nothing listens on the port, and whatever later
  listens on 127.0.0.1:<port> is reachable from your tailnet; the next `chi web --tunnel tailscale` adopts it and
  turns it off on exit, a plain `chi web` doesn't look.
- A chi web already on the port is refused ("stop that one first"): `--tunnel` starts its own.
- The `tailscale` it runs: `SAMAGOTCHI_TAILSCALE_CLI` if set, else `tailscale` on PATH, else the macOS app's
  `/Applications/Tailscale.app/Contents/MacOS/Tailscale`.
- Tailnet Lock off is a warning line, never a refusal.

- **Never Funnel** (`tailscale funnel`): it puts the name on the public internet. This recipe was checked on the
  tailnet only; Funnel requests weren't.
- Recommended: **Tailnet Lock** (`tailscale lock init`, see Tailscale's docs): new devices then need a signature from a
  device you trust before they join, not only Tailscale's coordination server's say-so. chi web works either way.
- What Serve sends (checked with Tailscale 1.104.2 on macOS): it **replaces** a client's `Tailscale-User-Login`,
  `Tailscale-User-Name`, `X-Forwarded-For` and `X-Forwarded-Host` (never appends); `X-Forwarded-For` is the
  requesting device's tailnet IP, Host the public name, and chi web's peer is 127.0.0.1. A process on this Mac can
  still reach 127.0.0.1:4567 directly with headers of its own: there the token decides, as with any proxy.
- While chi web isn't running Serve answers 502 for the name (checked). Not checked yet: requests from a tagged
  device (expect no user login, so refused with `identity_header` set), and whether the serve stays on across a
  reboot.
- A participant's link (`chi share`, the Invite dialog) is a `https://<machine>.<tailnet>.ts.net/…` link too: it opens
  only on a device on your tailnet (or one you shared this machine with in Tailscale); the grant still decides.
- Without Serve, a plain tailnet IP (`web.host: 100.x.y.z`) works like the LAN (see
  [chi web on your phone](cli.md#chi-web-on-your-phone)): token only, plain http in the browser (WireGuard encrypts
  the path) so no `Secure` cookie and no notifications, and no identity.

### While you were away

Come back to chi web after 45 minutes without a touch, a key or a scroll on any chi page, on any device, and one list over the
conversation says what happened: which sessions need you, what you were in the middle of (your last message, and any text
you left unsent), what finished and what still runs. A tap on a row opens that session, a finished one at the start of its
answer. Your phone and your desktop show the same list.

- It folds to one line ("While you were away: 2 need you · 3 finished") when you type, send or open a session. A tap on the
  line opens the list again.
- A finished session leaves the list when you open it or write in it, a question when it is answered, on any device and in the
  terminal too. When none is left the list is over. **Close** ends it at once, everywhere.
- Sessions that a schedule or another agent started are listed only when they need you or failed.
- A prompt you type in a terminal counts as being here; only looking at a page doesn't.
- With nothing finished and no question it comes only after 3 hours, or when you left text unsent.

There is nothing to set. chi web keeps when you were last here and the list's session ids in
`$XDG_STATE_HOME/samagotchi/web_away.json`: no names and no text. Deleting the file only forgets the current list.

### Phone notifications (Web Push)

chi web as an app on your iPhone's Home Screen that buzzes (the Watch too) when a session needs you: an
**approval**, a **question**, a **step-limit** question, a **card** that asks (check-in's Nudge / Keep going / Stop),
or a **failed turn**, also while the app is closed; chi web's schedule tick also says when it turned off a
recurring schedule that kept failing or being skipped ([docs/scheduling.md](scheduling.md#skip-not-failure)). A tap opens that session; once it is answered anywhere (the Mac,
the phone, `chi answer`), its notification goes when you open the app (or swipe it away; a failed turn's stays until
you do). Every push shows a notification: iOS turns off an app's pushes after a few that show none.

What it needs:

- chi web on an **https** public URL: `chi web --tunnel tailscale` ([above](#chi-web---tunnel-tailscale)) or a
  `web.public_url`. On the LAN's plain http there is no push (no secure context: the bell is hidden); use the tunnel.
- iOS 16.4 or later, and chi web **added to the Home Screen**: iOS gives push to a Home Screen app only.
- No Apple account or registration: chi web signs its pushes with a key of its own (VAPID).

Turning it on, on the phone: open the `Proxied:` link in Safari → Share → **Add to Home Screen** → open the **Chi**
app → tap the **bell** at the top → turn on **This device** in the sheet → Allow. A test notification arrives at once.
The app opens on the project chi web starts in (`web.start_dir`; the header's project picker switches projects), but its
notifications are every project's: opening it closes the ones whose question or card is no longer open and sets its
badge for every project, whichever project the page shows.
In a browser tab the bell stays the tab's own notifications (while the tab is in the background), as before.
The app uses the whole screen, under the status bar and the home indicator, and keeps its controls clear of them (the
notch too, held sideways); its status bar takes the page's background, dark or light with the system.

**The devices** (the bell's sheet in the app; a bottom sheet on the phone): this device first, with its switch (off
removes it from chi web and is the same as the bell turned off), then every other device chi web pushes to: its label,
the last delivery and the last error, a **Long turns done** switch each, and **Remove** (it can turn its bell on again
to come back). Devices made on an earlier public URL show as one line ("1 more device from an earlier address"): they
are never sent to; `chi web push rm ID` removes them. From the Mac: `chi web push ls` lists them, `chi web push test
[ID]` sends a test notification, `chi web push rm ID` removes one ([CLI](cli.md)). A device iOS dropped silently still
shows a recent delivery (Apple keeps accepting pushes for it): if one stops getting notifications, switch it off and on
there; the new subscription replaces the dead one.

- **What a tap opens**: the session, in its own project's view (the all view for a session in no project: no repository or marked folder), whichever
  project the app was showing; an open app window moves there.
- **What is sent**: the session's name and the reason ("needs approval", "needs an answer", "hit its step limit",
  "needs you", "turn failed", "done in N s"), never the question or the command, as the tab's notification on the
  Mac. The session's name shows on the lock screen and the Watch.
- **What Apple sees**: the push is end-to-end encrypted to the phone; Apple's push service sees that this machine
  pushes to that device, and when. A subscription holds no device name and no personal data (an opaque address on
  `web.push.apple.com` and two keys); chi names it itself ("iPhone · 2026-10-24", from the User-Agent's device class
  and the date).
- **When**: the same things the tab notifies for, still open 3 s after they came (3.5 s for a delegated child's
  approval, which its parent may relay instead); one push each. A delegated child's failed or finished turn is its
  parent's to report. **Done turns** (10 s or longer, or one nobody started: a delegate's report, a context change, a
  finished task) are **off** by default, per device: the **Long turns done** switch in the devices sheet turns them on.
- **Updates**: a new chi release ("chi X is available", once per version) and, with
  [`update.auto: install`](#unattended-updates-updateauto), how the automatic update went ("chi updated to X", "chi X
  didn't install", …): kept 24 h for an offline phone, `normal` urgency, never the file names.
- **Quiet while you look**: nothing is pushed while any chi web page (a tab on the Mac, or the app) is in front and
  was touched in the last 2 minutes; what came meanwhile is never pushed later (the page has it). A page left in
  front untouched stops quieting the phone after about 2 minutes.
- **Limits**: at most 30 pushes an hour (the rest are dropped, with one warning on chi web's terminal); a busy push service is tried once more. An approval or question asked while chi web was stopped or
  restarting (under an hour ago, still open) is pushed once when it starts; the first restart after updating may
  push one you already saw, once.
- **The files**: `$XDG_STATE_HOME/samagotchi/web-push/` (next to `web-token`): `vapid.pem` (chi web's key),
  `subscriptions.json` (the devices) and `sent.json` (what was pushed in the last day), 0600 in a 0700 folder; chi web refuses to start when others can read them.
  Subscriptions belong to the public URL they were made on: after renaming the machine or the tailnet, turn the bell
  on again on the phone (the old ones are never sent to). iOS can drop a subscription without telling chi web; if
  notifications stop arriving, turn the bell off and on again: the new subscription replaces the dead one.
- `web.push.enabled: false` turns it off; `web.push.contact` (a `mailto:` address or an `https://` URL; default:
  the public URL) is the contact the push services see in chi web's key. A value that is neither stops `chi web`
  (Apple refuses it); a `[chi web] the push service refused chi's VAPID token` line means the contact or the key was
  refused, and pushes stop until chi web restarts.
- The app keeps its own cookie (iOS copies Safari's when it is added, 400 days): `chi web --new-token` logs it out
  (it shows the "needs chi web's access token" page; paste the token there). Pushes keep coming meanwhile.
- chi web not running: no pushes (Serve answers 502; a tap couldn't open the page anyway).

## Surfaces: names for reply_for

A thin client says what its surface can show with `reply_for` on `POST …/ask`
([Replies that fit the surface](thin-clients.md#replies-that-fit-the-surface)):
the values, or a name. `voice` is built in (`formatting: plain`, `room: short`,
`choices: 3`, `detail: false`). Add names, or replace `voice`, under `surfaces:`:

```yaml
surfaces:
  watch: {formatting: plain, room: one_line, choices: 2, detail: false}
  voice: {formatting: plain, room: short, choices: 0, detail: false}
```

A value left out is the full one. chi web reads the name when the ask comes in,
and the session saves the values, so editing a name changes the next asks, not
old turns. A name whose values are wrong refuses only the asks that use it (400
`invalid_ask` names the entry).

## Unattended updates (`update.auto`)

By default chi web only tells you a release is out (`update.notify`, [CLI: Updating](cli.md#updating)). With
`update.auto: install` in `config.yml` it also installs the release its checker found, aged by `update.min_age_hours`
(24 h by default, so a release is never installed the day it ships), and goes on to `update.restart`:

```yaml
update:
  auto: install     # off (default): a notice only
  restart: idle     # idle (default): restart workers and chi web onto it; never: install only
```

Both are read when chi web starts (restart it to apply a change). What it does, in order:

1. **Waits for a quiet moment.** The install starts when no turn runs and no question waits for an answer in any
   session (checked every 5 minutes), no other update operation runs (the **Update** button, a restart, or a `chi update` in a terminal) and the
   install isn't blocked (a source checkout, Bundler, a RubyGems directory chi can't write: those stay a notice, with
   the command to run). `chi update` also merges the shipped bundles that live sessions read, hence "no turn anywhere".
2. **Installs** exactly the release the notice named, as the **Update** button does (the system bundle and shipped
   bundles are merged three ways; a file you edited takes a text merge, one with a real conflict stays behind, and the push counts both). The page's sticky toast says
   "Automatic chi update in progress" and its sheet shows the rows; with `update.restart: idle` no "installed"
   toast with **Restart** buttons follows (the run restarts by itself). A failed install is tried **once per version**:
   it pushes the failed row's reason and stays quiet until a newer release (or you, with the button) tries again.
3. **Restarts** (`update.restart: idle`). Stale workers first, only those whose session is idle and untouched for
   10 minutes (so nobody who is about to type loses their worker), and each worker still refuses by itself when
   something holds it ([sessions](sessions.md)). Then chi web itself, once no turn runs anywhere: it first runs the
   restart's own command with `--version` (20 s at most) and restarts only if the newest chi answers with the
   release's version; otherwise chi web stays up and the phone hears "chi X is installed; chi web didn't restart".
   The restart is the **Restart chi web** one: same port, same token, same Tailscale Serve handler, the open page's
   streams reconnect in a few seconds and a Reload toast follows. It doesn't wait for a page in front: the page isn't
   reloaded by itself, so a draft in the composer stays. A **Send** or **Allow** pressed in those few seconds fails
   with its error and leaves the text in the composer: press it again.
   The workers left are tried again every 5 minutes, by the same rule and from the restarted chi web too, for a day from
   the install; after that they wait for their own idle exit or the session's **Restart**. A newer release in that day
   installs as usual and takes them over.
4. **Says so.** The restarted chi web pushes "chi updated to X" ("chi web and 3 sessions restarted; 1 restarts when
   idle. Merged the update into 1 file you edited. 2 files stay behind."); the later restarts of those sessions push nothing more. With
   `update.restart: never` the push is "chi X is installed" and chi web and the workers move over when you restart them (the page's toast offers it). The push needs the phone set up
   ([Phone notifications](#phone-notifications-web-push)); without it the page's toasts and
   `$XDG_STATE_HOME/samagotchi/update_check.json` (`auto`) are the record.

**A chi installed some other way** (`chi update` in a terminal, a release newer than `update.min_age_hours` allows, a
hand `gem install`) gets steps 3 and 4 too, with `update.restart: idle` and an install that isn't blocked: chi web notices it,
waits for the next 5-minute look (`chi update` merges the bundles after installing the gem) and for the quiet moment of
step 1, then restarts as above, so chi web is on it within about 10 minutes when nothing runs. A release it can install
goes first. One run per version here too: a restart that didn't take isn't tried again.

The page offers no **Restart** buttons while chi web is going to restart by itself. They come back, as a toast, when it
won't (a failed run) or when something has held it for an hour (a forgotten question, a long turn); it keeps trying behind
them. Worker restarts in such a run show no toast unless one fails, and the sheet behind **View** has only **Close**;
the session's own **Restart** in its bar is always there.

There is no watchdog: chi web restarts into the newest chi it just proved can start, and nothing brings an old one
back by itself. To roll back, set `update.auto: off` (or the next check installs the release again), uninstall the newer
gem with the chi home's Ruby (`gem uninstall samagotchi -v Y`: chi always starts the newest one installed, so installing an
older gem beside it changes nothing), and restart chi web. `chi _X_ web` stays on X only with `update.auto: off`: a restart
starts the newest. `chi update --to` refuses a version that isn't newer than the running chi. The desktop helper isn't rebuilt (that
stays a manual `chi update`).

## All settings

Every setting below takes the three forms described in
[Environment variables](#environment-variables): a nested key in
`config.yml`, `SAMAGOTCHI_<DOTTED_NAME>` in the environment (not for one
marked config.yml only) and, where the CLI
column says so, a `--kebab-name` flag. The maps (`hosts:`, `models:`,
`model_aliases:`, `hooks:`, `guardrails:` rules, `bundles:`, `memories:`,
`append_system_prompt:`, `toolkit.kits`) are described in their own sections.

| Setting | Default | CLI | What it does |
|---|---|---|---|
| `default.model` | (required) | `--model` | The model a new session starts with; `host:model` pins a host; `host:served` is whatever that host serves now (The model a host serves now). |
| `default.input` | none | | Text pre-filled at the first prompt (a trailing space is kept); `--no-default-input` skips it. See [CLI](cli.md). |
| `default.max_tokens` | server's | yes | Most tokens one generation may produce (`n_predict` on a native llama.cpp host; OpenRouter: 32768 when unset). |
| `model.profile` | none | `--profile` | Prompt profile for every model (`qwen36`, `gemma4`); env and CLI only. See "Prompt profile". |
| `server.host` | `localhost` | yes | The model server when there is no `hosts:` map. |
| `server.port` | `8080` | yes | Its port. |
| `server.open_timeout` | `10` | yes | Connection timeout, seconds. |
| `server.read_timeout` | `600` | yes | Read timeout, seconds. |
| `server.first_token_timeout` | 120 remote, off local | | Seconds to the first token; `0` = off. `hosts.<name>.first_token_timeout` wins. |
| `server.stream_idle_timeout` | 120 remote, off local | | Seconds a stream that showed something may go without more; `0` = off. `hosts.<name>.stream_idle_timeout` wins. |
| `recap.enabled` | on | | `false` (or `recap: false`) turns the idle recap off. Per session too: `--set recap.enabled=false`, or `/recap off` in the session (see "Per-session settings"). |
| `recap.model` | session's | yes | Model that writes the recap: an id, alias or `host:model` (the host then picks where to ask; a bare id goes where a bare `--model` goes). `main:served` (or `served` with `recap.host_ref`) asks what the host serves now (the id last listed; a not-served refusal lists and asks once more). |
| `recap.host_ref` | session's | yes | A `hosts:` name to ask (`host:` is accepted too, also a host name, not a model ref). |
| `recap.base_url` | none | yes | An OpenAI API base to ask instead (`http://h:8081/v1`). |
| `recap.inactivity` | `180` | yes | Idle seconds before a recap. |
| `recap.timeout` | `30` | yes | Seconds a recap request may take. |
| `recap.min_user_turns` | `2` | yes | Prompts a session needs before it gets a recap. |
| `recap.sentences` | `2-4` | yes | Recap length, `N` or `N-M` (1–10). Per session too: `--set recap.sentences=3`. |
| `broadcast.active_hours` | `8` | | `chi broadcast` reaches a session a worker or a one-turn `--non-interactive` run has, or whose last turn ended within this many hours. See [Broadcast](broadcast.md). |
| `broadcast.ticket_pattern` | `\b[A-Z][A-Z0-9]+-\d+\b` | | A Ruby regex for ticket ids; one in the note and in a session's branch (any case) or prompts delivers the broadcast there. See [Broadcast](broadcast.md). |
| `broadcast.triage_model` | recap's | | The model that judges a recipient no tag matched (a model ref, as `recap.model`); unset: the recap's model, else `default.model`. A ~9B dense instruct model or larger; 4B-class ones say yes to nearly everything. See [Broadcast](broadcast.md#triage). |
| `broadcast.triage_host_ref` | none | | A `hosts:` name for the triage model. |
| `broadcast.triage_base_url` | none | | An OpenAI API base for the triage model instead (`http://h:8081/v1`). |
| `broadcast.triage_parallel` | `4` | | Triage requests at a time. |
| `broadcast.triage_deadline` | `20` | | Seconds triage may take in all; a recipient not judged by then gets the note unchecked. |
| `broadcast.threshold` | `0.5` | | The P(yes) a recipient needs, when the triage host gives logprobs; a plain yes or no is 1 or 0. |
| `session.idle_exit_minutes` | `30` | yes | An unused worker exits after this; `0` = never. |
| `session.project_env` | `mise` | | The commands a session's worker runs follow its project: `mise` runs them in the session folder's `mise env`, read once at worker start (`chi sessions restart` picks up a mise.toml edit); `off` doesn't ask mise: the tools keep the env of whoever started the worker (with a chi home, the home's `chi` still goes first on their PATH). See [Project env](sessions.md#project-env). |
| `session.carry_last_answer` | `true` | | A continue's carry notes hold the previous session's last answer after its recap; `false`: everything but the answer. See [Session chains](sessions.md#session-chains). |
| `session.keep_empty` | `false` | | Keep sessions nothing happened in. |
| `session.split_messages` | `true` | | Save a session's messages in their own file beside `<id>.json` (appended per save); a session read that way stays so. chi 0.201.0 and older show such a session as empty. Set `false` to save new sessions inline. `chi sessions migrate` converts saved sessions; see [sessions.md](sessions.md#messages-file). |
| `session.max_children` | `4` | | Running delegated sessions one session may have. |
| `session.delegate_reports` | `wake` | | When a delegate child ends a turn, its reply reaches the parent: `wake` runs an idle parent's turn for it, `queue` waits for the parent's next turn, `off` leaves it to `delegate_result`. |
| `session.task_wakes` | `wake` | | When a background task the session started (`task_create`, an `execute` handed over at its limit) finishes and the model hasn't seen it finish: `wake` runs an idle session's turn opened by a `TASK FINISHED` note, `queue` leaves the note for the next turn, `off` leaves it to `task_wait`. See [Finish wake](internals/background-tasks.md#finish-wake). The result of a plugin switch the agent asked for (`plugin_reload`) follows it too: `wake` starts a turn, `queue` and `off` leave a plain note for the next turn ([sessions.md](sessions.md)). |
| `session.max_wakes` | `10` | | Wake turns a session runs in a row with no human input: for delegate reports, finished background tasks, attached context and peer answers, and a visitor's turns (an agent's message in a session it doesn't drive, another session's `ask_session`; a message of yours that `forward` brought is never counted or refused); past it reports wait for the next turn, task finishes and context updates arrive as notes, and a visitor's message is refused (`max_wakes`). Your message, or the session's driver's, resets it. |
| `session.unanswered_minutes` | none | | Minutes an approval or the model's question waits for an answer before it closes by itself (nothing is approved: the call isn't run). Not set: 30 in a turn nobody is there for (a schedule started it, or a parent session's turn that a schedule started, or no person did and the session's turns are a schedule's); never in a turn you started. Each session reads its own: a child's card in its parent closes after the shorter of the two. `N`: every turn. `0` (or less), or no whole number (`off`): never. Caps, bundles' questions and the step limit always wait. Per session too: `--set session.unanswered_minutes=60`. See [When nobody answers](guardrails.md#when-nobody-answers). |
| `session.retention_days` | `14` | yes | Delete sessions not updated for N days; `0` = forever. See [Sessions](sessions.md). |
| `session.max_count` | `500` | yes | Keep the newest N; `0` = uncapped. |
| `session.keep_status` | none | yes | Comma list of statuses never pruned (a session a worker or `chi` has open is never pruned anyway). |
| `session.sweep_interval_hours` | `24` | yes | How often the retention sweep runs. |
| `schedule.auto_tick` | `false` | | `chi web`'s hub runs `chi schedule tick` too, sharing the schedule lock with cron. Off by default: cron or systemd is the documented driver. See [Scheduling](scheduling.md). |
| `schedule.tick_interval_minutes` | `5` | | How often the hub ticks when `schedule.auto_tick` is on, and how late a `catch_up: none` schedule may be before it moves to its next occurrence. |
| `schedule.default_keep_links` | `5` | | Chain links a schedule keeps behind its current one (`0` keeps all). Archived links are outside the retention sweep, so this is what bounds them. See [Scheduling](scheduling.md). |
| `schedule.default_max_failures` | `3` | | Consecutive failures that disable a schedule. |
| `schedule.default_max_skips` | `12` | | Consecutive busy targets that disable a schedule; `list` prints it as a time window. |
| `schedule.default_catch_up` | `once` | | An overdue schedule fires once at the next tick (`once`) or moves to its next occurrence (`none`). |
| `schedule.max_per_session` | `10` | | Enabled schedules one chain may hold. `schedule_task` (and `chi schedule add`) refuse past it, so a routine that re-schedules itself cannot pile up entries. |
| `schedule.max_total` | `50` | | Enabled schedules this machine may hold, across every chain. |
| `schedule.condition_timeout_seconds` | `30` | | How long a schedule's condition (`chi schedule add --if CMD`) may run, 1 to 300 seconds; one that runs longer is killed and counts as a failure. See [Conditions](scheduling.md#conditions---if). |
| `image.max_side` | `1568` | | See "Images". |
| `image.max_bytes` | `3750000` | | See "Images". |
| `image.max_per_request` | `20` | | See "Images". |
| `guardrails.enabled` | `true` | | `false`: no rules, and hooks' asks are dropped (a deny still applies). config.yml only: a worker unsets any `SAMAGOTCHI_GUARDRAILS_*` it inherits. See [Guardrails](guardrails.md). |
| `guardrails.mode` | `auto` | | Which rules vote: `auto` leaves out the rules tagged `modes: [strict]` (in the guardrails bundle: `git rebase`, writes and git outside the session's repo); `strict` runs them all. An unknown value warns and is `auto`. config.yml only. See [Guardrails](guardrails.md#modes). |
| `guardrails.small_models` | `auto` | | Which models get the `models: small` rules: `auto` (32B or less by the size in the name, an MoE's active size), a list of globs, or `[]`. config.yml only. See [Guardrails](guardrails.md#rules-for-some-models). |
| `guardrails.parent_answers` | `soft` | | Which options a parent agent (`chi answer`) may pick on a session's question, by their effect: `hard` (a deny, a Stop, a plain answer), `standard` (+ Continue and other spending options), `soft` (+ "Allow once"); never a wider scope or an allow on chi's own config. An invalid value warns and is `hard`. A session's own `parent_answers` (`chi --parent-answers`, `/parent-answers`) may only tighten it. Replaces `guardrails.parent_approvals` and `turn.parent_continue`. config.yml only: no environment variable (a parent can still pick the config dir with `XDG_CONFIG_HOME`). A convention for an honest parent, not a security boundary. See [Guardrails](guardrails.md#answers-from-a-parent-agent). |
| `guardrails.system_one.mode` | `off` | | System 1, the cheap judgment that answers an ask before the user sees it: `off` (the default), `audit` (judge every ask, log it, never decide), `on` (also allowed to allow a call once, behind the gates in [System 1](guardrails.md#system-1-experimental)). An unknown value warns and is `off`. Experimental. config.yml only. See [Guardrails](guardrails.md#system-1-experimental). |
| `guardrails.system_one.rules` | none | | The rule ids System 1 may answer for in `on` mode: `"git-push|git-rebase"` or a YAML list, parsed like `guardrails.small_models`. Nothing is auto-allowed while it is unset; the `chi-answer-piped`, `chi-answer-http`, `chi-command-http`, `chi-broadcast`, `chi-schedule-if` and `plugin-switch` rules never are, however they are listed. config.yml only. |
| `guardrails.system_one.repo_rules` | `git-merge` | | The rule ids whose record goes by repository: only this repository's asks count toward a clean record, and the rule never qualifies outside one. Other rules keep one record, so a deny in one repo holds them back everywhere. Same grammar as `rules`; `[]` for none. config.yml only. |
| `guardrails.system_one.threshold` | `0.8` | | The probability an auto-allow needs, over 0 and up to 1. With any other value System 1 allows nothing, and chi warns. config.yml only. |
| `guardrails.system_one.min_record` | `5` | | How many clean records a rule needs before System 1 is trusted for it: labelled asks of that rule, judged by the model that judges now, at the threshold the user allowed. Another model starts its own record. config.yml only. |
| `guardrails.system_one.message_approval` | `off` | | For a listed rule whose record is only too short, a second question to the judge: did the message you typed for this turn ask for this call? `off` (the default): not asked. `audit`: asked and logged, the card still shows. `on`: such a call is allowed once with no card, and it counts in the rule's record. An unknown value is `off`. Needs `guardrails.system_one.mode: on`; see [Asked for in your message](guardrails.md#asked-for-in-your-message). config.yml only. |
| `guardrails.system_one.message_approval_threshold` | `0.9` | | The probability that second question needs, over 0 and up to 1. With any other value no message approves a call, and chi warns. config.yml only. |
| `system_one.host` | none | | The `hosts:` entry serving `/v1/systemone` (a local Splash, or the hosted Jev API); unset: no judgment, by any use of System 1, so nothing auto-allows and every ask goes to the user. Moved from `guardrails.system_one.host`: while any of host, model and timeout_ms is still under `guardrails.system_one`, chi warns and nothing is judged. config.yml only. |
| `system_one.model` | none | | The judgment model; `served` is the one model `system_one.host` lists now (re-listed at most every 30 s; a not-served 422 is asked again once with the new id); unset uses the host's first model, and a host that names none has no judgment. Moved from `guardrails.system_one.model`. config.yml only. |
| `system_one.timeout_ms` | `2000` | | Milliseconds one judgment may take; a slower one is no judgment and the ask goes to the user. Moved from `guardrails.system_one.timeout_ms`. config.yml only. |
| `system_one.runs` | `on` | | Save each System 1 ask and what came of it, under the state dir, as long as sessions last (see [System 1's saved runs](system-one.md)); `off` stops saving. config.yml only. |
| `log.file` | state dir | yes | See "Debug Log File". |
| `log.disable` | `false` | yes | No file logging. |
| `log.level` | `info` | yes | `debug`, `info`, `warn`, `error`. |
| `status.line` | `on` | yes | The status row under the attached terminal's prompt, `on` or `off`. |
| `context.status` | `true` | yes | Context-usage telemetry for the model. See [context telemetry](internals/context-telemetry.md). |
| `context.window_tokens` | server's, else 256000 | yes | Context window when the server doesn't report one. `models.<key>.window_tokens` and `hosts.<name>.window_tokens` come first; see "The context window". |
| `models.<key>.window_tokens`, `hosts.<name>.window_tokens` | none | | A model's or host's context window when the server and its model list report none. |
| `llm_context.strategy` | `none` | | What the model is sent of the conversation: `none` (everything, unchanged), or a list of layers (`stale`, `forget`; `"\|"`-separated or a YAML list). `stale`: a file read that a later read covering its lines superseded (a read that came back whole: not the head/tail preview of a big file, nor cut at `max_tool_output_chars`) is sent as a stub (`[read] lib/x.rb lines 1-200: superseded by a later read`). With `llm_context.stale_edits: true` (opt-in, experimental) so is a read a later successful edit or write of the file superseded (`superseded by a later edit`); on the replay bench these stubs cost about 5x the tokens they free in re-prefill, and 26% of them were needed again (against a 6% base rate). No read of a file edited or written in the last `llm_context.protect_steps` steps is stubbed. When stubs reach the prompt is `llm_context.apply`: `next_request` sends a read a later read superseded from the next request, and an edit-driven stub at the end of a turn the model answered; `turn_end` sends them all at the end of a turn the model answered (a turn that ran out of steps keeps them staged; on the native loop against a local llama.cpp the turn-end warm-up prefills the edited prompt, elsewhere the next turn's first request carries the cache break); `payoff` sends the batch at a request when the tokens it frees are at least the tail after its earliest stub (what the server reads again), or the context is in the top `context.status_thresholds` bucket (which needs `context.status` on), else at the end of a turn the model answered; in that top bucket a batch of stale stubs alone still has to free a tenth of the tail, until the context is at/over 95% of the window itself. A re-read's tail holds the later read, so in practice payoff usually waits for the turn's end. `hard_edge` sends nothing at turn end; at a request it sends everything at once when the prompt about to be sent is at/over 95% of the window, or when a model forget (`by: model`) takes the whole staged queue with it; at/over 95% of a smaller budget it sends the batch when a forget is in it or it frees at least a tenth of the tail; with `context.status` off there is no estimate, so it acts as `payoff`. After a turn fails on a context overflow, or a full window cuts a reply short, each request sends everything staged, under every rule, until one succeeds. Each batch breaks the prompt cache from its earliest stub; `/stats` counts the re-prefilled tokens. The session keeps the outputs and the stubs it sent, so a `--resume` sends the same. `forget` (experimental) offers the model the `forget_outputs` tool; see "LLM context: the forget layer". An unknown name warns and is `none`. A session's own (`chi --llm-context`, `/llm-context`; "LLM context: a session's own strategy"), then `models.<key>.llm_context_strategy` and `hosts.<name>.llm_context_strategy` come first. |
| `models.<key>.llm_context_strategy`, `hosts.<name>.llm_context_strategy` | none | | A model's or host's `llm_context.strategy`. |
| `llm_context.apply` | `payoff` | | When a layer's edits reach the prompt (each batch breaks the prompt cache from its earliest edit): `payoff`, `next_request`, `turn_end` or `hard_edge` (nothing at turn end; at a request only at/over 95% of the window, at/over 95% of a smaller budget when the batch has a forget in it or frees at least a tenth of what the server reads again, or with a model forget; with `context.status` off it acts as `payoff`). An unknown value warns and is `payoff`. A session's own (`--llm-context-apply`, `/llm-context apply`), then `models.<key>.llm_context_apply` and `hosts.<name>.llm_context_apply` come first. |
| `models.<key>.llm_context_apply`, `hosts.<name>.llm_context_apply` | none | | A model's or host's `llm_context.apply`. |
| `llm_context.stale_edits` | `false` | | Opt-in, experimental: `stale` also stubs a read that a later successful edit or write of the file superseded. |
| `llm_context.protect_steps` | `3` | | `stale` never stubs a read of a file edited or written in the last N steps (tool batches; counted across the whole conversation, not only the turn). `0` turns the protection off. Under `forget`, `forget_outputs` refuses an output from the last N steps, and a read of a file edited or written in them unless the forget keeps some of its lines. |
| `llm_context.budget_tokens` | none | | A soft context budget in tokens (`64000` or `64k`, 4k to 10M, as `/llm-context budget` takes it); off when unset, `0` or `off`; a value out of range warns and is ignored. When set, the context status buckets (`context.status_thresholds`) count against it instead of the window (the smaller of the two), so the `[CONTEXT: …]` lines, `payoff`'s top bucket, `hard_edge`'s budget check (over it, small trims wait until they pay for the re-read; at/over 95% of the window itself everything goes in) and, under `forget`, the `forget_outputs` offers come under it. A session's own (`--llm-context-budget`, `/llm-context budget`; `off` there wins over the model's), then `models.<key>.llm_context_budget_tokens` and `hosts.<name>.llm_context_budget_tokens` come first. |
| `models.<key>.llm_context_budget_tokens`, `hosts.<name>.llm_context_budget_tokens` | none | | A model's or host's `llm_context.budget_tokens`. |
| `llm_context.cut` | `window` | | When chi shortens old tool outputs by itself: `window` (the next request would not fit the model's window, or was refused as too long), `budget` (at `llm_context.budget_tokens` too) or `off`. An unknown value warns and is `window`. `models.<key>.llm_context_cut` and `hosts.<name>.llm_context_cut` come first. See "LLM context: chi's own cut". |
| `models.<key>.llm_context_cut`, `hosts.<name>.llm_context_cut` | none | | A model's or host's `llm_context.cut`. |
| `llm_context.policy` | the subtask-boundaries line | | The sentence `forget_outputs`' description carries (the `forget` layer): "Tidy at subtask boundaries: once a subtask is done, forget its tool outputs and note what it established; keep anything you'll still edit against." Blank: none. Read when a session starts. |
| `context.chars_per_token` | `4.0` | yes | Estimate ratio when the server reports no usage. |
| `memory.index_warn_tokens` | `2500` | yes | The tokens one scope's memory index (project or system; sent with every prompt) may hold before a `memory_write`, `write` or `edit` that takes it over gets a note asking the model to tighten long index descriptions; `0`: no note. Estimated as characters / `context.chars_per_token`. `memory:` is its own section, not the `memories:` preload list. See [Memory](memory.md). |
| `memory.index_on_restart` | `keep` | yes | The memory lists in the system prompt when a session's worker starts again and only they changed. `keep`: the lists the session already sent stay, so a model server can reuse the conversation from its cache, and one context note tells the model which memories are new, edited or removed (at most 20; with more, or with any other change of the prompt, the current lists are sent). `fresh`: always the current lists. See [Memory](memory.md). |
| `context.status_thresholds` | `20,40,60,80` | yes | Percentages that put the estimate into a bucket; the rise into a guidance bucket (from the second up) leaves the model its own `[CONTEXT: …]` line, and the bucket decides the guidance. |
| `context.every_seconds` | `300` | | How often an attached context source's command runs when it has no `--every` (seconds, at least 30). See [Attached context](context.md). |
| `context.wake` | `true` | yes | A source whose update says `wake: true` may start a turn in a live, idle session (one per source per 10 minutes, within `session.max_wakes`); so may a session's pushed source's first push. `false`: updates wait as notes for the next turn. Attached context's only: a peer's messages have `peer.turns`. See [Waking](context.md#waking). |
| `peer.turns` | `3` | yes | Wake turns in a row a peer agent's messages may start (`chi peer say --wake`, a peer a loaded bundle declares), with no message typed in the web or a TUI in between (`chi send` doesn't count; the count survives a worker restart); within `session.max_wakes`. Then messages wait as notes, the say's line says so (`held: … (peer.turns)`), and the UIs hear it once. A message whose summary ends its verdicts with `VERDICT OK` wakes once to close the round, counted toward `session.max_wakes` only. `0`: a peer's message never wakes chi. Replaces `context.peer_turns` (no alias: an old key is ignored). See [peers.md](peers.md). |
| `peer.quiet_minutes` | `30` | yes | Minutes with no exchange between chi and a peer (no send to it, no message from it, no pairing; the link a continue came from counts too) after which the pairing is dormant: the peer's session may be cold. A send the model starts then asks you first (Send / Don't send) in a turn you started from the web or a TUI, and is refused at once in any other turn (a schedule's, a delegate's, a wake turn, `chi send`'s), the model told that you decide; "Don't send" holds for the rest of the turn. A `/claude …` or `/codex …` you type never asks. The status card says `quiet 2 h, still paired: a send from the model asks first`. The pairing stays: no need to pair again. `0`: never asks. See [peers.md](peers.md#quiet-pairings). |
| `context.candidates.mode` | `off` | | The candidate judge: `off` (the default: no conversation text goes to a System 1 host), `audit` (asks System 1 whether the session's work is about each proposed candidate and logs it in `context_candidates.jsonl`; attaches nothing), `on` (the same asks, acted on: attached at `threshold`, a card from `offer_threshold`; see [On mode](context.md#on-mode)). Its host and model are `system_one.host` / `.model`. config.yml only. See [The judge](context.md#the-judge). |
| `context.candidates.threshold` | `0.8` | | The probability at which the judge attaches a candidate in on mode (a judged line's `would: attach`). config.yml only. |
| `context.candidates.offer_threshold` | `0.6` | | The probability from which on mode shows the candidate's card, once (`would: offer`, below `threshold`). config.yml only. |
| `context.candidates.reask_after_turns` | `3` | | Owner prompts after a judged ask before the judge's one re-ask of that candidate. config.yml only. |
| `objectives.check_model` | none | | The model [Check this](sessions.md#objectives) asks, its one side request (a host:id, an alias, a host's model id); none: the session's own. **Each Check this sends that model's host up to 24,000 characters of the session's tool output, messages and the agent's visible answers, off the machine with a hosted model even from a local session;** known key shapes and `token=`-style values are redacted first, by pattern only. config.yml only. |
| `objectives.tracker` | `off` | | `on`: [the tracker](sessions.md#objectives) also runs by itself after a turn of the owner's (a prompt or a wake; not a participant's, not a `--non-interactive` run) that had a successful edit, write or execute and recorded no move, while an objective is active, on `objectives.check_model`; the owner's next turn cancels a read still out. **Each such run sends that model's host up to 24,000 characters of the session's tool output, messages and the agent's visible answers, off the machine with a hosted model even from a local session, without a tap;** known key shapes and `token=`-style values are redacted first, by pattern only. `off` (the default): only `/objectives track` and the web's Where are we? run it. config.yml only. |
| `objectives.system_one` | `off` | | `audit`: System 1 answers a yes/no per active objective on what comes in and goes out, saved as runs and acted on by nothing; see [System 1's saved runs](system-one.md#objectives-in-audit). `off` (the default): no conversation text goes to a System 1 host for this. Its host and model are `system_one.host` / `.model`. config.yml only. |
| `toolkit.default` | `lean` | | The toolkit a new session is stored on: the tools its prompts declare (`full`, `lean`, `child`, one of `toolkit.kits` or a bundle's). `chi --toolkit` picks one per session. See "Toolkits". |
| `toolkit.child` | `child` | | A delegate child's toolkit, unless its `delegate` call names one (`toolkit:`). See "Toolkits". |
| `toolkit.suggest.mode` | `off` | | `audit` asks System 1 for a toolkit suggestion without changing the session; `on` waits for it (up to `system_one.timeout_ms`) on an eligible turn and starts the session on a confidently suggested kit (Toolkits, On mode). The System 1 host, model and timeout come from `system_one.*`. config.yml only. |
| `toolkit.suggest.threshold` | `0.5` | | Minimum confidence for a non-default toolkit suggestion. config.yml only. |
| `toolkit.suggest.defer_turns` | `3` | | Maximum owner-prompt number for another ask after `undecided` (the owner's own prompts: not steers, notes, reminders or `!` command output). config.yml only. |
| `toolkit.suggest.defer_tokens` | `5000` | | Maximum estimated conversation size for another ask after `undecided` (characters / 4). config.yml only. |
| `reasoning_history` | `turn` | | Which of its reasoning a chat host's model gets back: `drop`, `turn`, `all`; environment only (`SAMAGOTCHI_REASONING_HISTORY`), below a session's own level (`/reasoning-history`), above the `models:`/`hosts:` entries. See "Reasoning history". |
| `thinking.level` | `default` | `--thinking` | `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` or `default` for every model; the flag and env outrank the `models:`/`hosts:` entries, the file's value doesn't; a session's own level outranks them all, and `--thinking` sets it on a session run (on `chi web` it sets this). See "Thinking". |
| `models.<key>.thinking`, `hosts.<name>.thinking` | none | | A model's or host's level. See "Thinking". |
| `hosts.<name>.models` | none | | The model ids a host serves whatever its `/v1/models` lists: a map of ids, or a plain list. See "Models a host serves but doesn't list". |
| `hosts.<name>.models.<id>.served` | none | | The models the host may answer that id with (exact ids, any case), or `any`: no served-model warning for those. See "Models a host serves but doesn't list". |
| `hosts.<name>.models.<id>.price` | none | | The model's price on that host, USD per 1M tokens: `input`, `output`, optional `cache_read` and `cache_write`. Estimates the cost a provider doesn't report. See "Prices". |
| `hosts.<name>.remote` | by address | | `true`/`false`: treat the host as a remote provider or a local server. See "Remote or local". |
| `memory.entry_warn_tokens` | `5000` | yes | The tokens one memory may hold (every read of it pays them; about 20K characters at the default `context.chars_per_token`) before a `memory_write`, `write` or `edit` that takes it over gets a note, once per crossing, asking the model to tighten it; `0`: no note. A memory that did not exist counts as 0 tokens. Not for a description-only write, a remove, `index`, a model overlay or a `model_notes_*` memory. Independent of `memory.index_warn_tokens`. See [Memory](memory.md). |
| `memory.read_max_chars` | `0` | yes | The most characters one `memory_read` result holds. `0`: no fixed cap, a memory is read whole (`max_tool_output_chars` does not apply to `memory_read`, in any form: one name, a comma list, a blank name). A positive value cuts a longer result and ends it with `[cut: N of M chars; the rest is in the memory's .md file in <dir>: read it with start_line]`. `memory:` is its own section. See [Memory](memory.md). |
| `max_tool_output_chars` | `10000` | yes | Characters of each tool output kept in the conversation (both loops). A longer one is cut: an `execute` result keeps its first and last lines with a gap line between them and is saved whole in the session's folder (`sessions/<id>/tool_output/`; the gap line names the file, and the model reads it there instead of running the command again); a `read` keeps its head and ends with the lines it shows and where to read on (`[cut: N of M chars; lines 1-304 of 1000 shown; read on with start_line: 305]`); a `web_fetch` keeps its head and is saved whole in the same folder (up to 500,000 characters), its last line naming the file; any other tool's keeps its head and ends with `[cut: N of M chars; read it in parts]`. `memory_read` is the exception: `memory.read_max_chars` caps it. See [Tool output guardrails](internals/tool-output-limits.md#the-runners-cut-max_tool_output_chars). A top-level key (see below). |
| `cache.warmup` | `auto` | | `auto`: after a turn, send the next turn's prompt (up to the next message) to a local llama.cpp host on the native loop, so the next turn prefills only its message; never a remote or `api: openai` host. `off`: never. See [prompt caching](internals/prompt-caching.md#the-turn-end-warm-up). |
| `cache.ttl` | `5m` | | How long Anthropic keeps the prompt-cache breakpoints of a Claude model on a remote host: `5m` (Anthropic's default) or `1h`. A 1h cache write costs 2× the input price (5m: 1.25×), a read the same 0.1×. It is also how long after a turn a peer's own message counts as finding the cache cold ([peers.md](peers.md#a-cold-cache)). See "Remote or local". |
| `cache.key` | `off` | | `session`: send the session id as `prompt_cache_key` to OpenAI's API and OpenRouter, which route and cache by it; no other host gets it. `off`: none. |
| `retry.max` | `5` | yes | See "Llama Network Retry Behavior". |
| `retry.base_delay` | `0.5` | yes | |
| `retry.max_delay` | `8.0` | yes | |
| `retry.empty_answer` | `1` | | Times a turn asks again after an empty answer (at most 3, `0` = off). See "Llama Network Retry Behavior". |
| `steer.cut_after` | `20` | | Seconds a generation must have streamed only thinking before a message sent as a cut (`/cut TEXT`, `chi send --cut`) cuts it; other messages go in at the next step; `0` = never. `models.<key>.steer_cut_after` and `hosts.<name>.steer_cut_after` come first; see [Messages during a running turn](#messages-during-a-running-turn-steer-and-cut). |
| `models.<key>.steer_cut_after`, `hosts.<name>.steer_cut_after` | none | | A model's or host's seconds a cut waits for its thinking: whole seconds, `0` = never (e.g. a slow local thinker). `/model` shows the resolved one. See [Messages during a running turn](#messages-during-a-running-turn-steer-and-cut). |
| `turn.max_iterations` | `300` | | A turn's step limit: model ↔ tool rounds before it stops and asks to continue (an integer ≥ 1). `--no-interrupt` turns get the larger of 1000 and this. See [CLI: Iteration Limit Behavior](cli.md#iteration-limit-behavior). |
| `update.gem` | `true` | | `false`: `chi update` never installs a newer gem (`--no-gem` for one run). See [CLI: Updating](cli.md#updating). |
| `update.bundles` | `true` | | `false`: `chi update` leaves the shipped bundles to `chi bundle upgrade` and doesn't ask other bundles' git addresses for a newer version (`--no-bundles`). |
| `update.desktop` | `true` | | `false`: `chi update` leaves the desktop helper alone (`--no-desktop`). |
| `update.notify` | `on` | | `on`: chi web checks RubyGems once a day and shows aged stable releases newer than both this chi and the newest installed chi; `off`: no thread or network check. |
| `update.auto` | `off` | | `install`: chi web installs the release its checker found (aged by `update.min_age_hours`) once no turn runs and no question waits in any session, as the **Update** button would (shipped bundles merged, a file that can't merge left behind, both reported), then pushes how it went; `update.restart` says what follows, also for a chi installed some other way (`chi update` in a terminal). An install that fails is tried once per version (a newer release, or the **Update** button, tries again). The check runs even with `update.notify: off` (which then only silences the page's and the phone's "available"). An install that can't run here (a checkout, Bundler, an unwritable gem dir) stays a notice. `off`: notice only. See [Unattended updates](#unattended-updates-updateauto). |
| `update.restart` | `idle` | | With `update.auto: install`: `idle` restarts the stale workers whose session is idle and untouched for 10 minutes, then chi web itself, once no turn runs anywhere and the newest chi has answered `chi --version`; it pushes "chi updated to X". `never`: the install only (the page's toast offers the restarts, workers also exit on their own when idle). |
| `update.check_hours` | `24` | | Hours between RubyGems checks (at least 1). The first check starts about 30 seconds after chi web starts. |
| `update.min_age_hours` | `24` | | A release must be this old before chi web offers it; `0` disables the age delay. |
| `kitty.listen_on` | none | | The desktop helper's kitty socket, copied from `kitty.conf`; unset = no kitty targets. See "Desktop helper: agents in kitty". |
| `kitty.binary` | `/Applications/kitty.app/Contents/MacOS/kitty` | | The kitty the helper runs `kitty @` with. |
| `kitty.agents` | `claude\|codex\|gemini\|aider\|opencode\|cursor-agent\|amp\|goose` | | Foreground programs whose kitty windows the helper lists, `\|`-separated (a YAML list works too); `*` lists every window. |
| `tmux.enabled` | `false` | | The desktop helper lists agents in tmux panes. See "Desktop helper: agents in kitty and tmux". |
| `tmux.binary` | none | | The tmux the helper runs; unset = the `tmux` on chi's PATH when the launch file is written. |
| `tmux.agents` | `claude\|codex\|gemini\|aider\|opencode\|cursor-agent\|amp\|goose` | | Foreground programs whose tmux panes the helper lists, as `kitty.agents`; `*` lists every pane. |
| `read.truncate_at_bytes` | `65536` | yes | A `read` result larger than this is cut to a preview. |
| `read.preview_bytes` | `12288` | yes | Size of that preview. |
| `read.hard_max_bytes` | `2097152` | yes | Largest file `read` opens. |
| `read.telemetry_threshold_pct` | `80` | yes | A `read` result that alone fills this % of the context window carries a token estimate. |
| `execute.truncate_at_bytes` | `65536` | yes | The same for `execute` output. |
| `execute.preview_bytes` | `12288` | yes | |
| `execute.telemetry_threshold_pct` | `80` | yes | |
| `execute.cut_head_chars` | `1000` | yes | An `execute` result over `max_tool_output_chars` keeps at most this many characters of its start (and never more than a quarter of the cap); its end gets the rest. |
| `execute.timeout_sec` | `120` | yes | Seconds one `execute` command may run before `execute.on_timeout` applies. |
| `execute.on_timeout` | `task` | yes | What happens to a command still running at that limit: `task` keeps it running as a background task (the result names its `task_id`; `task_wait` waits for it, `task_stop` stops it; also early, after 3 s, when a message from the user waits for the turn), `kill` stops it (and never hands over early) (`Error: command timed out after …s`). A `!cmd` follows it too, at the limit only; a `chi -p --non-interactive` run's is always killed. See [Background tasks](internals/background-tasks.md). |
| `execute.description` | `true` | | `execute` offers the model an optional `description` (a few words on what the command does), shown as the tool row's title in `chi web` and in place of the command in the TUI's tool line. `false`: the parameter isn't declared, and rows show the command's first step. |
| `tools.call_tool_declared` | `forward` | | A `call_tool` of a tool the session declares (`call_tool(tool: "read")`, `chi/read`, a layer's `forget_outputs`): `forward` runs it as the direct call (the same guardrails, approvals and hooks, no `via:`), `reject` answers `Error: read is declared …; call it directly`. See Toolkits. |
| `web.port` | `4567` | `--port` | `chi web`'s port. See [CLI](cli.md). |
| `web.host` | `127.0.0.1` | yes | `127.0.0.1`, `::1` or `localhost`; `lan` (this machine's private IPv4 address) or one of its IPv4 addresses also opens `chi web` to the network, with an access token, asked of this machine's 127.0.0.1 too (its `Local:` link carries a one-time code; `chi web --new-token` replaces the token; it is chi web's one access token, also used by `--tunnel` and `web.public_url`/a proxy). Anything else binds `127.0.0.1` with a warning. See [CLI: chi web on your phone](cli.md#chi-web-on-your-phone). |
| `web.markdown` | `false` | yes | Render answers as Markdown in `chi web`. |
| `web.working_set` | `true` | yes | The stage view's working set: the files, memories and URLs a turn brought into the model's context, in a rail in the stage, a footprint as each finished turn's block summary and a `set N` chip in place of the mem chip; `false` brings the mem chip back. `?working_set=1` or `?working_set=0` on the page URL overrides it for that page load. See [CLI: the working set](cli.md#the-working-set). |
| `web.stage_collapsed` | `false` | yes | Every session's stage in `chi web` starts folded to its status row (the running turn's prompt, steps and cloud behind ▴), a participant's page too. A session you fold or unfold by hand keeps its own fold in that browser (`chi_stage_collapsed:<session>`), whatever this says; one never touched follows it. Read when `chi web` starts: restart it after a change. |
| `web.reload_check` | `false` | yes | Opt-in: once each finished turn has moved into the history, the page reads the session again (one full read per turn end), draws that turn as a reload would and compares the two, strictly: a known divergence counts as a mismatch too. `chi web` logs one `reload_checked` line per check and a `reload_mismatch` line naming the kinds that differed, `excused` (the known divergences, `history_shape.js` `ACCEPTED`, that would explain them) and `explained` (all of them had one), with `turn_id`, `drawn` (the turn came back from its drawing, so a mismatch with `drawn: true` is a drawing bug), `undrawn` (how many of the reload's rows came without their turn's drawing, the page's plain fallback: 0 unless chi web missed a turn) and the worker's version: counts only, never content. The count is `grep -c reload_mismatch` over `grep -c reload_checked` in chi web's log, split by `excused`. The turn's own cards and questions are compared as data, apart from the history: what the page's stream said (`card_registry.js`) against what the read lists (CardStore), each card or question of this turn (`of_turn`) by its id, its kind, its status (answered, cancelled, still asking) and its summary line (a card's title); a difference counts as `card` or `question`. Bodies, buttons, folds, the tag a card is drawn in and where it sits are ignored (the history's compare leaves cards and questions out on both sides; their place is the specs'). A read that lists CardStore's cap of cards and questions may have lost an older one: a card the page has and such a read doesn't is no difference. A question the read gives no turn and no opening stamp for (an older worker) leaves the questions out. A page whose `app.js` is older than its `reload_check.js` (a mixed cache) compares no cards: its `reload_checked` line says `cards_compared: false`. Between-turn cards and notices stay with the e2e reload checks. Every open owner tab runs the check; `chi web` logs a turn's first report only, and starts over when it restarts. |
| `web.block_fix` | `auto` | | `auto`: a fenced block the owner's page can't draw in the newest answer (a `chi-ui` picks or walk, a bundle's diagram such as Mermaid) is asked for again, once, as a side request (no turn, no message; it shows as `block-fix` in `/stats`' side line). The fixed block draws in place, with "Drawn after a fix" under it, and the saved answer holds it, so the model's next turn sees it too (or only the page, when a turn started meanwhile). A fix that doesn't draw either, an older answer, and the third block of an answer get an "Ask in chat" button that fills the composer. `off`: the block stays source under its error line, as before, and `POST /api/sessions/:id/blocks/fix` answers `404`. Read when `chi web` starts. See [block-renderers.md](internals/block-renderers.md#a-failed-block-is-asked-for-again). |
| `web.annotate_presets` | `Agreed\|Could you please elaborate?` | yes | Quick replies next to Annotate in `chi web`, `\|`-separated (a YAML list works too); `""` in the file or on the CLI leaves only Annotate (an empty env value means the default). See [CLI](cli.md#web-annotate-presets). |
| `web.hidden_message_actions` | | | The bundles' buttons on an answer to hide in `chi web`: a list whose entries are a bundle (`btw`), one button (`btw/aside`) or `all` (one string with `\|` between them works too). A name that matches nothing hides nothing. The bundle's command still works when typed. Applies when a page next reads its session bar (a session switch or a reload at the latest), with no restart. See [Message actions](plugins.md#message-actions). |
| `web.editor` | `vscode` | yes | What a file ref in `chi web` (a file tool row's title, a diff line) opens, for a viewer on this machine: a preset (`vscode`, `vscode-insiders`, `cursor`, `zed`) or a URL template with `{path}` and an optional `{line}`; `none` turns refs off. See [Opening files from chi web](#opening-files-from-chi-web). |
| `web.start_dir` | the folder `chi web` runs in | | The folder `chi web` starts in (`chi web --start-dir DIR` for one run): its page (the printed link, a bare `/`, the LAN link and QR code, the Home Screen app) opens on that folder's project, outside a project (no repository or marked folder) on every session, and a new session from the all view starts there; the header's project picker switches projects. `~` and a relative path (resolved from your home folder) work; one that isn't a folder stops `chi web` from starting. `chi web` never changes its own folder. See [CLI](cli.md). |
| `web.ask_dir` | the `web.start_dir` folder | | The folder a thin client's one-call create (`POST /api/sessions` with `reply_for`, `timeout` or `request_id`, such as a phone Shortcut's) starts in when it names no `dir`, so the Shortcut can leave the folder out. `~` and a relative path (resolved from your home folder) work; one that isn't a folder refuses that create (400 `invalid_dir`), nothing started. Read at each create; a plain create without those fields never uses it. Only the owner's token creates sessions. See [A new session in one call](thin-clients.md#a-new-session-in-one-call). |
| `web.participants.expires` | `7d` | | How long a participant's link lasts unless `chi share --expires` says otherwise: `Nh` or `Nd`, 1h to 30d. See [participants](internals/participants.md). |
| `web.participants.cap` | `2.0` | | What a participant's turns, and the side calls they cause, may cost you in dollars unless `chi share --cap` says otherwise ($0 to $1000); at the cap their next comment is refused (429 `cap_reached`) and you get a notice. `chi share cap ID P DOLLARS` changes one grant's. |
| `web.participants.queue` | `3` | | How many of a participant's turns may wait behind their running one (0 to 20); one more is refused (429 `too_many_turns`). |
| `web.public_url` | | | Experimental. The https origin people open `chi web` at through an auth proxy (`https://host` or `https://host:port`, no path); set, every request needs the access token, this machine's too, and links use it. A value that isn't an https origin stops `chi web` from starting. See [Behind an auth proxy](#behind-an-auth-proxy). |
| `web.proxy.identity_header` | | | Experimental. The request header the proxy puts the signed-in user's email in (`X-Forwarded-Email` for oauth2-proxy), checked next to the token: only one the proxy sets *and* replaces. Unset or `none`: the token alone decides. See [Behind an auth proxy](#behind-an-auth-proxy). |
| `web.proxy.owner` | | | Experimental. Your email as the identity header carries it (any case): a proxied request is the owner only with this identity and the token. Unset: nobody is the owner by identity. Needs `web.proxy.identity_header`. |
| `web.push.enabled` | `true` | | Push notifications to a phone's Home Screen app (approvals, questions, step-limit questions, cards, failed turns; done turns per device) when the bell there is on. Does anything only with an https public URL (`web.public_url`, or `chi web --tunnel tailscale`'s) and once a device subscribed; `false` turns the pushes and the routes off. See [Phone notifications](#phone-notifications-web-push). |
| `web.push.contact` | the public URL | | The contact the push services see in chi web's VAPID token: a `mailto:` address or an `https://` URL. Anything else stops `chi web` from starting (Apple refuses it). |
| `history.file` | state dir | | Prompt history path, shared by the TUI and the web composer. |
| `no_interrupt` | `false` | `--no-interrupt` | Raise the step limit of a turn to 1000 (or `turn.max_iterations`, when larger); a top-level key. |
| `no_default_input` | `false` | `--no-default-input` | Don't pre-fill `default.input`; a top-level key. |
| `skip_agents_md` | `false` | | Don't load AGENTS.md; a top-level key (see below). |

`max_tool_output_chars`, `skip_agents_md`, `no_interrupt` and
`no_default_input` have no section: in `config.yml` they are top-level keys as
written (`max_tool_output_chars: 20000`).
