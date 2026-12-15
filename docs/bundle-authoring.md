# Writing a bundle

Read this first when someone asks for new chi functionality "as a bundle". It is the short path: the loop, the files, what a hook sees, how to test, and what goes wrong. The full references are in this same `docs/` folder: [plugins.md](plugins.md) (the API), [hooks.md](hooks.md) (event fields), [bundles.md](bundles.md) (shipped bundles).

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

`plugin.rb` defines `class Plugin` with `register(chi)`; `initialize(settings)` (optional) gets config.yml `bundles: my-bundle:` as a Hash with string keys, once, when the plugin loads. A value a session may set (`chi --set my-bundle.KEY=V`, listed in the manifest's `session_settings:`, typed with `{KEY: number}` so a value of another type is refused) is read from `ctx.settings` at call time. List what config.yml may set in `settings:` (`[greeting]`, or `{greeting: string}`): a typo there then warns. `chi bundle check --set KEY=VALUE` gives the sandboxed load a setting. A bundle can also draw a fenced block in chi web's answers, with no plugin code: `block_renderers:` and a script calling `chi.defineRenderer` ([plugins.md](plugins.md#block-renderers)); and ship a page: `pages:` naming a page script in `scripts:` ([plugins.md](plugins.md#pages)). **Experimental:** `panels:` declares what chi web's bars show of the bundle (a `session_bar` panel in the owner's info bar, a `participant_bar` line a participant sees through `visible_to: <bundle>.<action>`), served with no plugin loaded; `check` lists each panel and who sees it, and the kit's `bundle.panels(seen_by: :participant)` gives what that role sees ([plugins.md](plugins.md#panels)). A plugin that outgrows one file lists its other top-level `.rb` files under `plugin: parts:` (`client.rb: sha256:`, at most 16; `check --fix` fills the shas, and warns of a top-level `.rb` they don't list): chi loads them in that order, then `plugin.rb`, into one namespace, so a part reopens `class Plugin` and a class body uses only what an earlier part defines; never `require_relative` one ([plugins.md](plugins.md#a-plugin-in-several-files)).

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

Match on `result:`, not `output:`. An execute's result is its `stdout:` and `stderr:` blocks (each left out when empty), then `exit: N` (`exit: 0 (no output)` when both were empty); a non-zero exit makes `status:` `"error"`. Act through `ctx`: `ctx.notify(text, level: :warn)`, `ctx.steer(text)` (a line the model reads before its next step), `ctx.card(…)`, `ctx.stop_turn(reason)`, `ctx.ask_user(…)`, `ctx.data_dir` (the bundle's state folder), `ctx.session_dir` (this session's, removed with it), `ctx.cwd`, `ctx.log`. In a test, each recorded notice, steer or stop names its hook as `"plugin.rb (bundle my-bundle)"`, the plugin's label. A bundle hooks events from its plugin only: class-file hooks (`hooks/*.rb`, a manifest `hooks:`) are retired, and chi refuses a source that has them ([hooks.md](hooks.md#class-file-hooks-are-retired)).

## A chip in chi web's session bar

Something that holds for the whole session (a budget, a remote job) can be a chip of the bundle's own after the bar's sources, its card a text and up to 4 buttons: `ctx.chips` ([plugins.md](plugins.md#chips-ctxchips)). A `/deploy` that keeps one:

```ruby
chi.command("/deploy", "show or clear the deploy chip: /deploy, /deploy done", anytime: true) do |args, ctx|
  next "deploy: needs a chi with ctx.chips" unless ctx.respond_to?(:chips)
  next(ctx.chips.remove("deploy") ? "deploy: cleared" : "deploy: no chip") if args.strip == "done"
  ctx.chips.set("deploy", label: "deploy · running", state: :warn, at: Time.now, body: "Started **#{Time.now.strftime("%H:%M")}**.",
                          actions: [{ label: "Mark done", command: "/deploy done", primary: true }])
  "deploy: chip set"
end
```

In a test the chips are in memory: `bundle.command("/deploy")`, then `bundle.chips["deploy"]["label"]` is `"deploy · running"`. Live: `chi bundle install --dev .`, then `/deploy` in a chi web session; the chip shows (warn's look, `· now` ticking up), a tap opens its card, **Mark done** runs `/deploy done` (its reply in the conversation) and the chip goes. The same chip again writes nothing, so a hook may set it every time (`after_generation`, never `generation_progress`). Mark the manifest `requires_chi_next: ctx.chips` until a release has it.

## A panel with a form

A panel in chi web's info bar can show a command's answer: the manifest's `view:` names a private command of the bundle, and the panel draws its `ctx.reply` (rows, buttons, a form, a value shown once), for the owner only. A tiny to-do list (`spec/fixtures/todo_panel_bundle`, which chi's own specs run):

```yaml
# manifest.yml
panels:
  - { name: todo, slot: session_bar, label: to-do, title: To-do list, view: /todo }
```

```ruby
class Plugin
  def register(chi)
    chi.command("/todo", "the to-do list; /todo TEXT adds one", private: true,
                params: { text: { rest: true, max: 120, placeholder: "Something to do" } }) do |args, ctx|
      file = File.join(ctx.data_dir, "todo.txt")
      File.write(file, "#{args["text"]}\n", mode: "a") if args["text"]
      items = File.exist?(file) ? File.readlines(file, chomp: true).last(50) : []
      ctx.reply(body: "#{items.size} to do", rows: items.map { |item| { title: item } },
                actions: [{ label: "Add", command: "/todo", ask: ["text"], open: true, primary: true }])
    end
  end
end
```

`params:` declares the fields: typed as words in a terminal (`/todo buy milk`), sent by name from the panel's form (the Add button's `ask:`). `private: true` keeps the answer to whoever asked, and only a private command may return a reply. A view's command needs no field (here `text` is optional): opening the panel asks it with none, and never starts the session. In a test, `reply = bundle.command("/todo", values: { "text" => "milk" })`, then `reply.rows.last[:title]` is `"milk"`, and `bundle.panels(seen_by: :owner).first.view` is `"/todo"`. The rules and limits: [plugins.md, A reply](plugins.md#a-reply-ctxreply) and [Panels](plugins.md#panels).

## Testing it

`chi bundle new` writes a Minitest test that passes as written: copy its shape. The kit (`samagotchi/testing`) loads the bundle's source through chi's own loaders in a sandbox (temp HOME, config and state) and records what it did: `load_bundle`, then `bundle.command` / `bundle.fire`, and the effects in `bundle.notices`. `bundle.ctx.data_dir` and `sandbox.state_dir` are that test's temporary state, never the user's (the scaffold's plugin, tested):

```ruby
require "minitest/autorun"
require "samagotchi/testing/minitest"

class MyBundleTest < Samagotchi::Testing::Case
  def test_command_and_failed_execute_notice
    bundle = load_bundle(File.expand_path("..", __dir__), settings: { "greeting" => "hi" })
    assert_equal "hi, there", bundle.command("/my-bundle")
    bundle.fire(:after_tool_call, tool: "execute", status: "error", call: { name: "execute", content: "false" },
                                  result: "exit: 1 (no output)", output: "[execute]\nexit: 1 (no output)")
    assert_equal "the command exited 1", bundle.notices.last.text
    assert_equal File.join(sandbox.state_dir, "plugins", bundle.name), bundle.ctx.data_dir
  end
end
```

`bundle.tool_call` runs guarded hooks; `bundle.tool` calls a registered tool. `bundle.steers`, `cards`, `stops` and `questions` record effects; `bundle.answer` / `model_answers` provide `ask_user` / `ask_model` answers. `bundle.judgments` answers `ctx.judge` and records its asks and runs (each judgment is on in the kit, off in chi until the user sets it); `bundle.http.stub` stubs `ctx.http`; `bundle.question_asked(text, question:)` fires `:question_asked` and returns the refs; `sandbox.config`, `sandbox.fake_executable` and `bundle.install` cover setup. The kit's `ctx.declared_tools` is every tool, as on `full`; in chi a `chi.tool` is declared only on `full` and by a kit's `add:`, and on `lean` or `child` the model reaches it with `find_tools` (`chi/<name>`) and `call_tool` ([Toolkits](configuration.md#toolkits)), so `bundle.set(declared_tools: %w[read])` tests that case and the tool's description should be easy to search. A `chi.audience` bundle tests what a role sees with `bundle.audience(:participant)`: `sees(events:, messages:)`, and `probe` (empty when no leak case gets through). The full list is in [plugins.md, Testing a bundle](plugins.md#testing-a-bundle-experimental). The kit is experimental (it may change before chi 1.0). A failing matcher that meets `ENV` prints `#<the process ENV, contents not shown>`, not your keys. If a test needs a fake of chi's own (a stub of a `Samagotchi::` class, a hand-built `ctx`), that is a gap in the kit: say so to the user rather than reaching into chi.

## Pitfalls

- **Sandbox and ENV.** A standalone `Testing::Bundle` snapshots `ENV` when built and restores it at shutdown; see [Testing a bundle](plugins.md#testing-a-bundle-experimental).
- **Shas.** Every file the manifest names has a sha256 line, and an edit makes it stale: the install then warns of a checksum mismatch (not for `install --dev`; `chi bundle check` does), and a line with no sha installs unchecked. `chi bundle check --fix` rewrites them; run it after the last edit.
- **requires_chi.** Use the chi the user runs (`chi --version`): a bundle whose `requires_chi` that chi doesn't meet is now **refused at install** (`--force` is the only way past it), not just unloaded. `check` warns when the plugin calls something newer than the floor (`ctx.http` 0.80.0, `ctx.cost` 0.83.0, `ctx.usage` 0.100.0, `ctx.sessions.children` 0.34.0), or a keyword added later (`ctx.ask_model(model:)` 0.80.0, `ctx.sessions.send(delivery:)` 0.64.0, `chi.toolkit(prompt:)` 0.72.0, `chi.toolkit(groups:)` 0.121.0, `chi.tool(declare:)` the release after 0.194.0, `chi.toolkit(tools:)` the release after 0.211.0), written on `ctx` / `chi` itself rather than through a variable, or when the manifest itself uses a key newer than the floor (`block_renderers:` 0.151.0, `settings:` 0.143.0, `session_settings:` 0.84.0, `context_providers:` 0.32.0): an older chi ignores that key.
- **A typo in an API call.** `check` warns (`api`) on a call or keyword this chi lacks, on any path; for a newer chi on purpose, guard it with `ctx.respond_to?(:name)`.
- **trust_level.** Leave it out. `reviewed` / `trusted` are for someone who reviewed the bundle, not its author.
- **Restart.** A session loads bundles when it starts: after a settings change, the user starts a new session (or `chi sessions restart ID`). After an install, the user's `/reload NAME` loads its plugin in a running session (not a guard, nor one with more than hooks, commands, tools and prompt sections).

For a plugin that cannot be replaced safely, call `chi.no_reload "reason"` in `register`;
`/reload NAME` then requires a restart (except `/reload NAME --out` for a test bundle). Use
`chi.on_reload` for a temporary refusal, and `ctx.reload` in the replacement to read the old
version and form; the check runs separately for at most two seconds.
- **chi's internals.** A bundle may use `chi.*`, `ctx` and the names [plugins.md, Stable for bundles](plugins.md#stable-for-bundles) lists; any other `Samagotchi::` name may change in any release (`check` warns: `boundary`).
- **Load errors.** A plugin that raises at load is skipped and the session goes on: `check` shows the error at its `plugin.rb:LINE`.
## Verifying it live

`chi bundle try . -p "..."` **is** the live check: a real model turn on the installed bundle, with its trace (tools, plugin, notices, cards). Don't repeat it with `chi send` sessions on the user's own install. After the final `chi bundle install .`, `chi bundle list` showing the bundle and its version is enough. Then tell the user what it adds, how to use it, and that a new session picks it up.
