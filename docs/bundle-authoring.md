# Writing a bundle

Read this first when someone asks for new chi functionality "as a bundle". It is the short path: the loop, the files, what a hook sees, how to test, and what goes wrong. The full references are in this same `docs/` folder: [plugins.md](plugins.md) (the API), [hooks.md](hooks.md) (event fields), [bundles.md](bundles.md) (shipped bundles). Separate: [panel and chip examples](bundle-authoring-ui.md), [a bundle's own repo](bundle-authoring-repo.md).

## The loop

```
chi bundle new my-bundle     # ./my-bundle: manifest.yml, plugin.rb, test/my_bundle_test.rb, README.md
cd my-bundle                 # edit plugin.rb and the test
chi bundle install --dev .   # once while iterating: link this folder; edits load in the next session or at /reload NAME
chi bundle check --fix       # manifest, files, shas (--fix rewrites them), requires_chi, install + load in a sandbox
chi bundle test              # tests on chi's own Ruby and lib (exit status: the tests')
chi bundle try . -p "Say hello"  # one real model turn; trace the bundle in an isolated install sandbox
chi bundle uninstall my-bundle && chi bundle install .  # at the end: leave dev mode, copy it in
```

The loop is **edit → `check --fix` → `test` → `try`**. `install --dev .` links the folder once, so a new session loads your edits with no reinstall, and in a running one `/reload NAME` loads the plugin's files as they are now (a plugin with hooks, commands, tools and prompt sections only; a part added to the manifest needs `install --dev .` again first; `try` doesn't need the link: it installs into its own sandbox). A brand-new bundle can be tried the same way in your running session before any install: `/reload NAME --from PATH` loads its plugin as a test bundle and `/reload NAME --out` takes it out (hooks, commands, tools and prompt sections only; the agent may ask for either with `plugin_reload`, which you approve on a card: [plugins.md](plugins.md#loading-and-when-it-fails)), then `check`, `test` and `try` as above. For a bundle that is installed, `/reload NAME --from PATH` tries the plugin straight from a working folder (a copy you edit, a new part included), `/reload NAME --back` goes back to the version that ran before when an edit breaks (it reads no folder, so it works after the folder moved on), and `/reload NAME --save DIR` keeps a version's exact files; tried versions last while the session's worker runs ([cli.md](cli.md#session-commands)). Memories are copied: re-install with `--force` from the same PATH to pick up memory edits. At the end, `uninstall NAME` leaves dev mode and a plain `install .` copies the bundle in (chi refuses it over a dev link). Dev-linked scripts aren't chmodded: chi warns with a `chmod +x PATH/scripts/x` hint; set the bit on the source.

`check` prints one finding per line (`error|warn|info CODE file[:line]: message (fix: hint)`), exits 1 on any error and installs into a temp sandbox, not the user's config or state; run it after every edit. `check` and `test` run the bundle's plugin in their own process, as written: run them on code you'd install.

## Trying a bundle

After `chi bundle check --fix`, run `chi bundle try . -p "Say hello"` for one real model call using the user's configured hosts and keys. It installs the bundle plus chi's shipped guardrails and a default $1 cost cap, then prints tool calls, hook notices, cards, questions, the answer, token totals and cost.

The child uses a temporary config, state and working directory; the user's other bundles and memories aren't loaded, nor are the current project's `AGENTS.md` / `CLAUDE.md` files. This is not a security sandbox: the bundle and tools run with the user's real HOME and account, and can access files and services available there. Use `try` only with code you trust. See [CLI: Trying a bundle](cli.md#trying-a-bundle) for flags, `--json`, `--keep` and exit statuses.

## The files

```yaml
# manifest.yml
name: my-bundle              # a plain name; chi bundle install takes it from here
version: 0.1.0
scope: system
description: "What it adds, in one line"
requires_chi: ">= 0.85.0"    # the chi it needs (new writes the running one; check warns when a call needs newer)
plugin:
  file: plugin.rb
  sha256: sha256:<hex>       # `chi bundle check --fix` fills it; never compute it by hand
# files:                     # memories it installs (top-level *.md); without files: every *.md but README & co.
#   my_notes.md: sha256:<hex>
# needs: [gh]                # outside commands it relies on
```

`plugin.rb` defines `class Plugin` with `register(chi)`; `initialize(settings)` (optional) gets config.yml `bundles: my-bundle:` as a Hash with string keys, once, when the plugin loads. A value a session may set (`chi --set my-bundle.KEY=V`, listed in the manifest's `session_settings:`, typed with `{KEY: number}` so a value of another type is refused) is read from `ctx.settings` at call time. List what config.yml may set in `settings:` (`[greeting]`, or `{greeting: string}`): a typo there then warns. `chi bundle check --set KEY=VALUE` gives the sandboxed load a setting. A bundle can also draw a fenced block in chi web's answers, with no plugin code: `block_renderers:` and a script calling `chi.defineRenderer` ([plugins.md](plugins.md#block-renderers)); and ship a page: `pages:` naming a page script in `scripts:` ([plugins.md](plugins.md#pages)); and bring a terminal command, `command:` ([plugins.md](plugins.md#a-terminal-command)). **Experimental:** `panels:` declares what chi web's bars show of the bundle (a `session_bar` panel in the owner's info bar, a `participant_bar` line a participant sees through `visible_to: <bundle>.<action>`), served with no plugin loaded; `check` lists each panel and who sees it, and the kit's `bundle.panels(seen_by: :participant)` gives what that role sees ([plugins.md](plugins.md#panels)). A plugin that outgrows one file lists its other top-level `.rb` files under `plugin: parts:` (`client.rb: sha256:`, at most 16; `check --fix` fills the shas, and warns of a top-level `.rb` they don't list): chi loads them in that order, then `plugin.rb`, into one namespace, so a part reopens `class Plugin` and a class body uses only what an earlier part defines; never `require_relative` one ([plugins.md](plugins.md#a-plugin-in-several-files)).

## What a hook sees

`chi.on(event) { |event, ctx| … }` gets a Hash. The events, in a turn's order: `session_start`, `before_turn`, `before_generation`, `generation_progress`, `after_generation`, `before_tool_call`, `question_asked`, `after_tool_call`, `after_turn`, `session_end`, between turns `peer_wait_ended` and `participants_changed` (fields: [hooks.md](hooks.md#hook-events)). A symbol not in that list is never fired (`check` warns). The two a bundle wants most, for an `execute`:

```ruby
# before_tool_call: vote on the call before it runs
{ type: :before_tool_call, iteration: 1,
  call: { name: "execute", content: "rm -rf build" }, params: "execute rm -rf build",
  guardrail: verdict,        # event[:guardrail].deny!("why") / .ask!("why"); ctx.stop_turn denies and stops the turn
  context: { cwd: "/work", repo_root: nil, branch: nil, session_id: "…", interface: :worker, origin: nil },
  targets: { command: "rm -rf build", paths: [], cwd: "/work", repo_root: nil, outside_repo: false, git_dirs: [] },
  blocked: false, block_reason: nil }

# after_tool_call: what it did
{ type: :after_tool_call, iteration: 1, tool: "execute", status: "error",   # "ok" | "error" | "blocked" | "stopped"
  call: { name: "execute", content: "make test" }, elapsed_ms: 812,
  result: "stdout:\nok\n\nstderr:\n1 failed\n\nexit: 1",                    # the tool's own text, never cut
  output: "[execute]\nstdout:\n…" }                                          # what the model reads: may be cut
```

Match on `result:`, not `output:`. An execute's result is its `stdout:` and `stderr:` blocks (each left out when empty), then `exit: N` (`exit: 0 (no output)` when both were empty); a non-zero exit makes `status:` `"error"`. Act through `ctx`: `ctx.notify(text, level: :warn)`, `ctx.steer(text)` (a line the model reads before its next step), `ctx.card(…)`, `ctx.stop_turn(reason)`, `ctx.ask_user(…)`, `ctx.data_dir` (state shared by all projects), `ctx.session_dir` (this session's, removed with it), `ctx.cwd`, `ctx.log`. In a test, each recorded notice, steer or stop names its hook as `"plugin.rb (bundle my-bundle)"`, the plugin's label. A bundle hooks events from its plugin only: class-file hooks (`hooks/*.rb`, a manifest `hooks:`) are retired, and chi refuses a source that has them ([hooks.md](hooks.md#class-file-hooks-are-retired)).

## Testing it

The [testing and pitfalls reference](bundle-authoring-testing.md) has the test-kit example, capabilities and gotchas.
`Samagotchi::Testing::Install.registered` reports commands, tools, hooks, inits, toolkits, tool sources, peers,
prompt sections, audiences, services and judgments for the bundle.

## Pitfalls

See the [testing and pitfalls reference](bundle-authoring-testing.md) before publishing.
## Verifying it live

`chi bundle try . -p "..."` **is** the live check: a real model turn on the installed bundle, with its trace (tools, plugin, notices, cards). Don't repeat it with `chi send` sessions on the user's own install. After the final `chi bundle install .`, `chi bundle list` showing the bundle and its version is enough. Then tell the user what it adds, how to use it, and that a new session picks it up.
