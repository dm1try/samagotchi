# Bundle testing and pitfalls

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

The scaffold's third test runs a whole turn in a real session: chi builds every event itself, so no field can be guessed wrong. It installs the bundle first, so run `chi bundle check --fix` after an edit. In a test that fires an event by hand, the kit refuses a value of a kind chi never sends there.

`bundle.tool_call` runs guarded hooks; `bundle.tool` calls a registered tool. `bundle.steers`, `cards`, `stops` and `questions` record effects; `bundle.answer` / `model_answers` provide `ask_user` / `ask_model` answers. `bundle.judgments` answers `ctx.judge` and records its asks and runs (each judgment is on in the kit, off in chi until the user sets it); `bundle.http.stub` stubs `ctx.http`; `bundle.question_asked(text, question:)` fires `:question_asked` and returns the refs; `sandbox.config`, `sandbox.fake_executable` and `bundle.install` cover setup. `start_session(dir).turn("prompt", answers: ["the model's answer"])` runs whole turns in a real session when one hook alone doesn't show the behaviour. An answer can also be a callable, called when the model is asked and returning `"text"` or an answer hash; `session.command(line)` runs a bundle command between turns or from such a callable mid-turn. For example, with `call` a tool-call answer:

```ruby
nudge = -> { session.command("/checkin nudge"); call }
session.turn("look", answers: [call, call, nudge, "found it"])
```

The kit's `ctx.declared_tools` is every tool, as on `full`; in chi a `chi.tool` is declared only on `full` and by a kit's `add:`, and on `lean` or `child` the model reaches it with `find_tools` (`chi/<name>`) and `call_tool` ([Toolkits](configuration.md#toolkits)), so `bundle.set(declared_tools: %w[read])` tests that case and the tool's description should be easy to search. A `chi.audience` bundle tests what a role sees with `bundle.audience(:participant)`: `sees(events:, messages:)`, and `probe` (empty when no leak case gets through). The full list is in [plugins.md, Testing a bundle](plugins.md#testing-a-bundle-experimental). The kit is experimental (it may change before chi 1.0). A failing matcher that meets `ENV` prints `#<the process ENV, contents not shown>`, not your keys. If a test needs a fake of chi's own (a stub of a `Samagotchi::` class, a hand-built `ctx`), that is a gap in the kit: say so to the user rather than reaching into chi.

## Pitfalls

- **Sandbox and ENV.** A standalone `Testing::Bundle` snapshots `ENV` when built and restores it at shutdown; see [Testing a bundle](plugins.md#testing-a-bundle-experimental).
- **Worktrees.** `ctx.data_dir` is shared by every session on the machine, and `ctx.repo_root` is another folder in each git worktree. Key what belongs to the project by `ctx.project.root`, keep paths in a key relative to the checkout, and never let a permission reach further than what the user allowed. Test it with `sandbox.worktrees` ([What am I saving, and who owns it?](plugins.md#what-am-i-saving-and-who-owns-it)).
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
