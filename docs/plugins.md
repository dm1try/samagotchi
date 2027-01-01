# Plugins

A bundle can ship one Ruby file, its **plugin**, that adds slash commands,
tools, hooks and background setup to every session. Its hooks are ordinary
bundle hooks ([hooks.md](hooks.md)). Its commands and tools work like chi's
own.

This page is the plugin API and its reference. What each shipped bundle does for a user (btw, mcp, cost-cap,
claude-peer…) is in [bundles.md](bundles.md).

Writing a bundle? Start with [bundle-authoring.md](bundle-authoring.md): the `chi bundle new` / `test` / `check`
loop, the event shapes, the kit, the pitfalls.

## A bundle with a plugin

```
my-bundle/
  manifest.yml
  plugin.rb
  identity.md        # optional, like any bundle's memories and guardrails/
  README.md          # never a memory (nor CHANGELOG, LICENSE, ...): see memory.md#what-a-bundle-owns
```

```yaml
# manifest.yml
name: my-bundle               # the bundle's name for every source (a git URL too): a plain name, no / (not . or ..)
version: 1.0.0
plugin:
  file: plugin.rb
  sha256: sha256:6a1a7022…   # shasum -a 256 plugin.rb
  # required: true           # optional: a guardrail plugin; if it fails to load, every tool call is
                             # denied (see chi.on's on_error: :fail_closed; chi 0.157.0 or newer)
  # parts:                   # optional: more .rb files of the plugin, loaded in this order before file:
  #   client.rb: sha256:…    # (see "A plugin in several files" below; needs chi 0.183.0)
requires_chi: ">= 0.1.28"    # optional: a gem-style requirement (">= 0.1.28, < 0.2"); the bundle's rules check it too
                             # every key below has a chi floor: check warns when requires_chi admits a chi that never read it
# requires_chi_next: true    # shipped bundles only, ignored by chi: rake release:bump raises requires_chi
                             # to the chi being released (docs/releasing.md)
session_settings: [cap]      # optional: the settings a session may set (chi --set my-bundle.cap=3);
                             # {cap: number} types them: number (or off), boolean, string or any
settings: [greeting]         # optional: the keys config.yml bundles: my-bundle: may have, written the same way
                             # (any also takes a mapping or a list). With it, another key warns; a session
                             # setting needn't be listed twice
needs: [gh]                  # optional: outside commands it relies on (see memory.md#bundles-that-need-outside-commands)
```

The file must be a `.rb` name in the bundle's top directory. It defines a
class named like the file (`plugin.rb` → `Plugin`, `my_plugin.rb` →
`MyPlugin`), and that class has a `register(chi)` method:

```ruby
# plugin.rb
class Plugin
  def initialize(settings)        # optional: config.yml bundles: my-bundle:
    @greeting = settings.fetch("greeting", "hello")
  end

  def register(chi)
    chi.command "/hello", "greet, and say what the plugin sees" do |args, ctx|
      who = args.empty? ? "there" : args
      ctx.card(id: "hello", title: "#{@greeting}, #{who}",
               body: "This session has **#{ctx.messages.size}** messages.",
               actions: [{ label: "Again", command: "/hello again" }])
      "#{@greeting}, #{who} (#{ctx.messages.size} messages)"
    end

    chi.tool "echo_args", "Echo the arguments back.",
             params: { text: { type: "string", description: "Any text to echo", required: true } },
             label: "echoing" do |args, _ctx|
      "echo: #{args["text"]}"
    end

    chi.on(:after_turn) do |_event, ctx|
      File.open(File.join(ctx.data_dir, "turns.log"), "a") { |f| f.puts(ctx.session_id) }
    end
  end
end
```

`spec/fixtures/sample_plugin_bundle` is this bundle, plus the `/hello-slow`
of [anytime](#anytime-true) and the `save_note` tool (see `chi.tool` below). Install it with
`chi bundle install spec/fixtures/sample_plugin_bundle`.

Settings work as they do for hooks ([hooks.md](hooks.md#settings)). An
`initialize` that takes an argument gets the bundle's section of config.yml
`bundles:`, as one Hash with string keys. It runs once, when the plugin loads, before any session: it never
sees a session's own `--set` values. A value a session may set is read from `ctx.settings` in the handler or
command that uses it (see [Per-session settings](#per-session-settings)).

A config.yml `bundles:` name that no installed bundle has shows a warning when a session starts, in every UI (`config>`…);
so does a key or a value's type the manifest's `settings:` rules out. It warns only: the session goes on, and a
bundle with no `settings:` has its keys left alone. `chi bundle check --set` warns the same way (`settings`).

### A plugin in several files

A plugin too big for one file lists its other files under `plugin: parts:`, each with its sha256 (`chi bundle check
--fix` fills them in):

```yaml
plugin:
  file: plugin.rb
  sha256: sha256:…
  parts:
    client.rb: sha256:…
    http_client.rb: sha256:…
```

- A part is a `.rb` name in the bundle's top directory, not the plugin file's own nor another part's, in any case
  (`Plugin.rb` beside `plugin.rb` is one file on a case-insensitive disk), listed once; at most 16. It is installed
  beside the plugin file in `plugin/`, checked like it at every load, and listed by `chi bundle status`, `diff`,
  `build` and `uninstall`. `chi bundle check` warns when a `.rb` in a subdirectory would be left out of the install.
- chi evaluates the parts **in the listed order**, then the plugin file, all into the same fresh module, so they
  share one namespace. Only the plugin file names the class chi builds; a part usually reopens it
  (`class Plugin; class HttpClient …`).
- Order matters only for what a class or module body uses as it is read: a superclass, an `include`d module, a
  constant set from another file's. A method body resolves constants when it runs, after every file is loaded.
- A part that reopens `class Plugin` before a plugin file that declares `class Plugin < Base` raises "superclass
  mismatch": the part must name the same superclass (and so must load after the file that defines `Base`).
- Not `require_relative`: a file pulled in that way skips the sha256 check, is cached by Ruby across reloads (a
  reload would keep the old classes) and defines its constants outside the bundle's namespace. `chi bundle check`
  warns of one (`require-relative`), and `/reload`'s answer and `plugin_reload`'s card name the files a literal
  `require_relative` gives, as a hint.
- A bundle that uses `parts:` should require a chi that reads them (`requires_chi`): an older chi would install the
  plugin file alone. `chi bundle check` warns of a `requires_chi` below 0.183.0, the
  release that brings parts. A record written that way is refused at load with `bundle NAME's
  plugin parts aren't installed (reinstall the bundle)`.

## The API: `register(chi)`

### `chi.command(name, description, anytime: false, private: false, params: nil) { |args, ctx| … }`

This adds a slash command. `name` is `/name`: a lowercase letter first, then a–z, 0–9, `_` and `-`, at most 32 characters after the `/`.
`args` is the text after the name, stripped, or `""` when there is none (a Hash of fields with
[`params:`](#params-a-commands-fields)). The block returns the text to show (a String), or nil to show nothing (a
private command may return a [reply](#a-reply-ctxreply)). If the block raises, the user sees `/name: <error>`.

A plugin command works in both UIs, and in a `chi -p "/hello" --non-interactive` one-shot:

- **Attached TUI** (the default `chi`): the worker's snapshot names the
  session's commands, so the TUI sends `/hello` to the worker and Tab
  completes it. It needs a worker started after the bundle was installed.
- **Web**: typed in the composer; a `/` opens a list of the session's
  commands (arrows move, ⏎ or Tab picks, Esc closes). A card's action button
  runs it too. A [private](#private-true) command is not in the list and,
  typed there, is refused: its place in chi web is its panel.

A line that is not a known command keeps its old meaning: in the terminal
`/foo` goes to the model as a prompt; the web refuses it and names the
commands it knows.

Any whitespace may follow the name, a newline too: `/hello` on its own line
with text under it runs `/hello` with that text as `args` (its inner lines,
blank lines and indentation as typed; only the ends are stripped).

#### `anytime: true`

A plugin's normal command waits for its turn: typed while a turn runs, it is
refused as busy (the web puts it back into an empty composer; a plugin command can't
ask to run after the turn, as the built-in `/model X` does). An `anytime: true` command
runs **at once, on its own thread, beside the running turn**, and the turn
goes on:

- In a worker (attached, web) it runs as soon as it arrives. It is never
  queued, so it is never busy, mid-turn or at the turn's end. The UIs show
  its line when it arrives (its `command_queued` says `anytime: true`),
  then its cards and notices **as it shows them**, and its output (the
  `command_ran`) when it finishes. So a card can say "working…" first and
  be replaced by the result.

Between turns an anytime command runs like any other, except that its
cards print as it shows them rather than after its output.

An anytime command's cards and notices belong to the command, never to the
running turn: they are not rows of the turn's step, and their events carry
`anytime: true`.

Its block runs on another thread than the turn, so it must be thread-safe:

- Read the conversation through `ctx.messages`, a frozen copy. While a turn
  runs, a worker's holds that turn so far; a `--non-interactive` one-shot's
  is the conversation **before** that turn (`ctx.messages_partial?` says so).
- Show things only through `ctx` (`ctx.card`, `ctx.notify`), and return
  the text to show.
- Keep your own state (instance variables) behind a `Mutex` if two
  commands, or a command and a hook, may touch it at once.

```ruby
chi.command "/hello-slow", "greet after 2 s, even mid-turn", anytime: true do |args, ctx|
  sleep 2
  ctx.card(title: "slow hello, #{args.empty? ? "there" : args}",
           body: "Ran beside the turn; it saw #{ctx.messages.size} messages.")
  nil
end
```

#### Commands that ask: `ctx.cache_confirm`

A command whose change restarts the model server's prompt cache (one that changes the text of a
[prompt section](#chiprompt_sectionname--ctx---and-chiprompt_changed)) asks first, as `/thinking` and `/toolkit` do:
`ctx.cache_confirm(line, changed:)` returns nil when it may apply now, or a confirm to return with the command's
text, `[text, confirm]`, changing nothing. `line` is the command line that applies it (without `--yes`), `changed:`
whether your text would change. chi decides the rest: it asks only a person at a web tab or a TUI (never `chi send`,
a delegate or `chi -p`), only once the session has a model reply, never for a line with `--yes` (or `-y`), and
writes the confirm's text (that the next turn reads the conversation again, and its size; on an `api: anthropic` host,
that preserved thinking is dropped; then `Nothing has changed yet: send … --yes to apply.`). The TUI prefills
`line --yes`; the web shows a warning block titled `Apply change?` with that cost sentence and an **Apply** button that
sends it (the confirm's `title`, `body` and `button`: chi's own commands name their change there), and the command
then runs again with `--yes` in `args` (drop it from your words). Outside a command (a hook, an init task, your
own thread) it is always nil. A plain String or nil return is unchanged.

A command that asks must not be `anytime: true`: its Apply would be lost. Needs chi 0.132.0.

```ruby
chi.command "/tone", "show or set this session's tone" do |args, ctx|
  word = (args.split - %w[--yes -y]).join(" ")
  ask = ctx.cache_confirm("/tone #{word}", changed: word != current_tone)
  next ["Switching to #{word} restarts the prompt cache.", ask] if ask

  save_tone(word)
  @chi.prompt_changed!
  "tone: #{word} from the next turn"
end
```

#### `params:`: a command's fields

`params:` declares the command's fields, and `args` is then a frozen Hash of them by name (String keys), not the
text. A field is `name => {type:, required:, enum:, choices:, default:, label:, placeholder:, help:, description:,
max:, rest:, input:}`, every key optional:

- `type` is `"string"` (the default), `"number"` or `"boolean"`. Names are as a page parameter's (a lowercase letter,
  then a–z, 0–9, `_`, at most 24), at most 8 fields.
- `enum:` lists the values it takes; `choices:` (`{ "3d" => "3 days" }`) gives a form's picker its words, and a value
  outside it is still taken (use `enum:` to refuse one). `default:` fills a field not given, and is checked as a value.
- `label`, `placeholder`, `help` (a line under a form's field) and `description` (what the field is for, shown by
  `/help NAME` and behind an ⓘ next to the field in chi web's forms) are texts of at most 200 characters. `max:` is a text's most characters.
- `rest: true` (a text, one field at most) takes every loose word left when its turn comes in the declared order.
- `input: "email"` (a text's only value) is a hint for a screen alone: a phone shows its email keyboard, with no
  capitals and no spell check; chi checks nothing by it and a terminal ignores it.

chi checks the declaration when the bundle loads: a bad one is a load error.

A person types the fields as words, in the declared order, or by name (`--cap 2.5`, anywhere in the line); quotes
keep words together as a shell reads them. With the example below, `/invite Alex B --cap 2.5` and `/invite --cap 2.5
"Alex B"` are the same: the `rest:` name takes every word that no option took. A bare `--flag` sets a boolean field. A form (chi web's panel)
sends them by name instead (`values:`), never both. A blank field counts as not given; `default:` fills it, and a
`required: true` field with no default refuses it. A wrong field never reaches the block: the user sees
`/invite: cap: a number, like 2 or 2.50`.
A bare `--` ends option parsing; any later `--` is a literal word.

To refuse a field the block checks itself, raise `Samagotchi::Plugin::CommandError.new("too many invites", field:
"cap")`: the user sees `/invite: too many invites` (no error class), and a form outlines the field. Any other error
shows its class, as before.

```ruby
chi.command "/invite", "invite someone",
            params: { name: { required: true, rest: true, max: 64 }, cap: { type: "number" } } do |args, ctx|
  "invited #{args["name"]}#{" (cap #{args["cap"]})" if args["cap"]}"
end
```

The test kit takes fields too: `bundle.command("/invite", values: { "name" => "Alex" })`. Needs a chi newer than 0.205.0: an older one refuses the keyword, and the plugin doesn't load (set `requires_chi`).

#### `private: true`

A private command's answer goes only to whoever asked: no other screen sees its line, its fields or its output,
and nothing of it is kept in the session (no `command_queued`, no `command_ran`, nothing in a history). Use it for
an answer that holds a secret, such as an invite link. It is always `anytime: true` (it runs beside a turn), and its
name matches in any case (`/Invite Alex` is `/invite`), so an odd casing is never a model turn.

It runs only when asked in its own place: typed in a chi terminal (attached, the one-shot) or from its panel in chi
web. chi waits for its answer up to 10 s (past it the asker reads `/invite did not answer within 10 s. It may still
finish, but its answer won't come here, and anything it would show only once (a link, a token) is lost. Check before
you run it again.`; a late answer is dropped), and runs at most 4 at once in a session (a fifth is told to try again). Sent any other
way (as a message, `/cut` or `/queue` of it, `chi send -m`, by an agent or a participant, with images) it is
refused: `/invite answers only where it was asked: type it in a chi terminal`. A new
session whose first message is one (`chi send --new -m "/invite Alex"`) loses it from its preview as its worker
starts; until then the session lists may show it.

One gap stays: a message (`chi send -m "/invite Alex"`, or a page that doesn't list the command) to a session whose
worker doesn't start in time can fall back to the session's input file and the owner's own ↑ list, since without a
worker chi web doesn't know the command is private.

`private:` needs a chi newer than 0.205.0, as `params:` does. Its log lines name the command only. In the worker, a private command's link facts (chi web's address, as the
asker reached it) are core's own: a bundle meets them only in the link `ctx.grants.invite` builds
([Grants](#grants-ctxgrants)).

#### A reply: `ctx.reply`

A private command can answer with a reply instead of text: return `ctx.reply(...)` from its block. A reply is a
card's words (`title`, `body`, `rows`, `actions`; see Cards) with more a list can say, and it goes only to the
screen that asked: chi web draws it in the command's panel, a terminal prints it as it prints a card.

```ruby
chi.command "/team", "list the team, cap or invite", private: true,
            params: { action: { enum: %w[list cap revoke], default: "list" }, who: {},
                      dollars: { type: "number", label: "Cap $" },
                      account: { placeholder: "Their account", input: "email" } } do |args, ctx|
  ctx.reply(
    body: "Two people", warn: ("Anyone with a link can join." if open_links?),
    rows: [{ title: "Alex", note: "here now", sub: "spent $1.20", dot: true },
           { title: "Bo", sub: "capped at $2", dot: :off, state: :warn },
           { title: "Cy", sub: "revoked", group: "Ended" }],
    actions: [{ label: "Cap", row: 0, command: "/team", values: { action: "cap", who: "p_ab12cd", dollars: 2 },
                ask: ["dollars"] },
              { label: "Revoke", row: 0, command: "/team revoke p_ab12cd", confirm: "End Alex's access?" },
              { label: "Invite", command: "/team", ask: ["account"], open: true, primary: true }],
    secret: { text: link, label: "Alex's link", note: "Shown once.", qr: true })
end
```

- **A row**: `title`, `note` (a few words after it), `sub` (a line under it), `dot` (`true` or `:on`: the mark is
  on; `:off`: grey, "not now"; `false` or left out: no mark, so `dot: here?` works), `state` (`:ok`, `:warn`,
  `:error`), `group` (rows of a group fold under "Ended (2)"). A row needs a `title` or a `sub`. Up to 50 rows, 3
  actions a row (`row:` its index), 6 more for the reply.
- **Lengths**: every text but `body:`, `warn:` and the secret's `text` (refused when too long, never cut) is one
  line, cut to its most: a reply's `title` 200, a row's
  `title` 200, `sub` 300, `note` 80, `group` 60; an action's `confirm` 300; a secret's `label` 120, `note` 500. An
  unknown key anywhere is the command's error, as a list over its limit is.
- **An action** is a card's (`label`, `command` or `url`, `row`, `primary`) plus `confirm:` (the screen asks
  first, at a form's submit too, and draws it in the danger colour), `open: true` (drawn open as a form, its label on the submit; not on a row's action;
  without it the fields open where the button is), `values:` (sent with it by name) and `ask:` (the fields the
  screen asks for first). `values:` and `ask:` are for a private command with `params:`: chi reads the asked
  fields' labels, choices, defaults and `input:` from that command's `params:` when the reply is built, and a
  value given for an asked field is what it starts with. An unknown command or field, or `values:`/`ask:` on a
  public command, is the command's error. Every text is UTF-8. A terminal prints each action as the line to type:
  `→ /team cap p_ab12cd DOLLARS`.
- **`warn:`**: one paragraph in the warning look. **`body:`** and `warn:` are markdown in chi web.
- **`secret:`** `{text:, label:, note:, qr:}`: a value shown once (one line, no control characters, at most 4096
  characters), in a
  read-only field with Copy (and Share… on a phone), with `qr: true` its QR code. `label` says what it is in a few
  words ("Alex's link"): the field's name for a screen reader and the phone's share sheet title. A terminal prints
  it whole on its own line, the QR code under it on a terminal. With `qr: true` the text is at most 2953 bytes (what a QR code holds); a longer one is the command's error.

A reply is never kept or announced: no event, log line, session file or history has a word of it; its `inspect`
names none. A **public** command that returns one is answered with its error (`/x: a reply answers only a private
command (private: true); return text`): its answer would go to every screen. In the test kit,
`bundle.command("/team")` returns the reply (`Samagotchi::Plugin::Reply`: `rows`, `actions`, `secret`, and
`to_wire`, what a screen gets). Needs a chi newer than 0.205.0 (guard it with `ctx.respond_to?(:reply)`).

#### `/help`

`/help` (itself an anytime command) lists every command the session knows:
chi's own, each bundle's with the bundle's name, and the terminal UIs' own
(`/exit`, `/detach`, `/stats` …), marked where they run: `terminal only`,
`web only`, or `terminal and web only` (`/cut`, `/stats`). A command with `params:` lists its fields
(`fields: name, cap`), and a private one says `answers only where it was asked`.
It works in both UIs. `/help NAME` (with or without the leading slash) shows
a command's usage and one line per field; a field's `description:` is shown
first, then `help:`, then `label:`, followed by its `choices:` or `enum:`
values when present. A typed field error points to `/help NAME`; form errors
continue to outline the field.

### `chi.annotation(label, command:, template: "{quote}", send: false)`

This adds a pill to the web's selection bar. Selecting text in an answer, a
thinking block, a step, a tool row or your own message shows
`[ Annotate | <presets> ┊ <plugin pills> ]`; a plugin pill prepares a command
line of the plugin from the selection:

```ruby
chi.command "/claude", "…", anytime: true do |args, ctx| … end
chi.annotation "Confirm with Claude", command: "/claude validate"
```

Clicking it on a thinking line fills the composer with

```
/claude validate
From your thinking:
> the quoted line

```

and the caret goes under the quote, for your note; Send runs `/claude` with
everything after the name as `args`.

- `label`: the pill's text, 1–40 characters. Its tooltip adds the bundle.
- `command:`: `/name` or `/name words`, and `/name` must be a command **this
  plugin** registers (checked once `register` returns, so the order of the
  calls doesn't matter; another one's is a load error). At most 5 per plugin.
- `template:` goes on the lines under the command line, filled in the
  browser: `{quote}` the labelled quote block Annotate makes, `{text}` the
  selection alone, `{source}` where it came from (`answer`, `thinking`,
  `step`, `tool`, `user`). Another `{x}` stays as written. Each line's
  trailing blanks and the blank lines at either end are dropped, and
  indentation is kept (code stays indented).
- **Fill** (the default) never sends: an empty composer gets the line; a
  composer that already starts with the same command line gets the quote
  appended (several selections collect under one command); any other draft
  stays, under the command line and the quote.
- `send: true` sends the line at once (the pill is marked ↗). While a turn
  runs, such a pill is disabled unless its command is `anytime`: it would
  come back busy. A fill pill always works; a typed command refused as busy
  comes back into the composer.

Pills ride on their command's listing (the worker's snapshot): a muted
bundle's go with its command, and a session's pills need a worker started
after the bundle was installed. Up to 3 show inline, the rest behind `⋯`.
Web only: the terminals type the command (`/claude validate <text>`).

### `chi.tool(name, description, params:, schema:, label:, preview:, targets:, refs:) { |args, ctx| … }`

This adds a tool the model can call. A session's toolkit decides whether it
is declared, as for a built-in ([Toolkits](configuration.md#toolkits)): `full`
(and any kit on `base: full`) declares it, in the system prompt and in the
chat path's `tools:`, after chi's own tools; a kit that doesn't list it (`lean`,
`child`) leaves it **reachable**, found with `find_tools` as `chi/<name>` and
run by `call_tool` as the tool itself ([the chi group](#chitool_sourcecall-acts_as-label-wait-prefix));
`add:` declares it there, `remove:` takes it away. New sessions start on `lean`,
so by default your tool is reachable, not declared. If every session should see
it at once, use [`declare: :always`](#declare-which-kits-declare-it).

- `name`: a–z first, then a–z, 0–9 and `_`, up to 48 characters.
- `params`: `{ name => property }`, where a property is a JSON Schema
  property (`type:`, `description:`, `enum:`, `items:`, `properties:` …) plus
  `required: true`. The type defaults to `"string"`.
- `schema`: instead of `params`, the parameters as one JSON Schema object
  (`{ type: "object", properties: {…}, required: [...] }`), an MCP server's
  `inputSchema` for example.
- `label`: the activity line's verb (`echoing`). The default is `calling tool`.
  The web shows it in place of the tool's name, in its rows, step titles and
  tally (the mcp bundle's `chrome: screenshot`).
- `preview`: `->(args) { "…" }` for the activity line's parameters. The
  default is `key="value"` for each argument (a list or object as JSON). If
  it raises, the default is shown. Both are saved with the call's result, so
  a web page reloaded later shows the same row: the web server doesn't run
  plugins.
- `targets`: `->(args) { { paths: [...], writes: true, command: "…", cwd: "…", acts_as: "…", args: {…}, label: "…" } }`,
  each key optional, says what a call acts on, for [guardrails](#guardrails).
- `refs`: `->(args) { [{ kind:, target:, label:, actions: [] }, …] }`, what the call's row traces to in the web
  (display only, the model never sees them). See [Refs on a tool's row](#refs-on-a-tools-row).
- `declare`: `:always` or `:kit`, which toolkits declare it (below); omitted, a kit's list decides, as for a built-in.
- `privilege`: `"<this bundle>.<action>"`, a bundle privilege: the tool is kept for the owner on a participant's pair
  turn (below); another bundle's prefix is a load error.
- `participant`: gone since `privilege:` replaced it: passing it is a load error (below).

The block returns the result text. If it starts with `Error:`, it counts as
a failure. If it raises, the model gets `Error: <message>`. To return images
too, see [Returning images](#returning-images).

#### `declare:`: which kits declare it

- **`declare: :always`**: every toolkit declares it (`lean`, `child`, a config kit on `lean` that no `add:` of
  yours reaches) unless the toolkit or the session removes it (`remove:`, `--no-tool`, `/toolkit remove`). For a
  tool every session should have, such as the knowledge bundle's `knowledge_search` or web-search's `web_search`; it
  costs its declaration's tokens in every request, so keep its description short.
- **`declare: :kit`**: only a toolkit that adds it declares it (a kit's `add:`, `--tool`, `/toolkit add`), never
  `full` by itself: for tools a kind of session needs (the knowledge bundle's catalog tools, which the coordinator
  kit adds). A kit that doesn't add it doesn't "leave it out": no prompt names it (not the not-loaded line, not
  `find_tools`' description) and `full` shows no chip for it, so registering one leaves the system prompt and the
  declared tools of every session that doesn't add it as they were. Where the tool index is up (an MCP server, a kit
  leaving built-ins out) `find_tools` finds it and `call_tool` reaches it as `chi/<name>` (a kit's chip lists it as
  reachable; on a host that loads tools it is among the deferred ones, after the cached part), but it never brings
  `find_tools` and `call_tool` into a session that had none. Called by its own name where it isn't declared, it gets
  the unknown-tool answer.
- Anything else is a load error (`tool x: declare must be :kit or :always`). A changed `declare:` in
  `chi.replace_tools` is a change (the prompts are built again). The toolkit report (`chi toolkit report`) grades an
  `:always` tool covered on every kit but one removing it, and a `:kit` one only by a kit's adds.
- `declare:` needs a chi newer than 0.194.0: an older chi refuses the keyword, a load error, so a bundle passing it
  sets `requires_chi` past that (`chi bundle check` warns on a lower one).

#### `privilege:`: a bundle privilege

`privilege: "<this bundle>.<action>"` declares a **bundle privilege** for the tool: the name `<bundle>.<action>`
(`Web::Roles::BUNDLE_NAME`'s shape). It keeps the tool for the session's owner: a
[participant's](cli.md#participants) pair turn that calls it, by its name or through `call_tool` (`chi/<name>`), is
refused by the pair boundary (`PairBoundary::BUNDLE_OWNER`, [guardrails](guardrails.md#a-participants-pair-boundary))
before any path or command check and before any ask: the owner is never asked about a call that is refused anyway,
and the handler never runs (the registry entry's `participant:` reads `:deny`). A tool without one is left to the
boundary's checks (one whose `targets:` name no command or path asks the owner). A handler that runs another bundle
tool itself, not through a tool call, goes around the boundary: that is the bundle's to check. Which non-owner roles
hold a bundle privilege is core's `Web::Roles::BUNDLE` (a participant holds the participants bundle's
`participants.view`; the owner holds every one), one list for the names bundles declare, and a
principal's `permits?` answers them ([web frontend](internals/web-frontend.md#privileges)).

A bundle may name only `<its own name>.<action>`: another bundle's prefix is a load error (`tool x: privilege
"knowledge.manage" must be my-bundle.<action>, this bundle's own`), in `chi.tool` and in a `chi.replace_tools` set
alike. It is per tool, not per argument: a rule on a call's arguments stays in the handler,
with `ctx.turn_author`. A changed `privilege:` in `chi.replace_tools` takes effect from the next call without
building the prompts again (it never reaches them). It needs chi 0.204.0: an older chi refuses the keyword, a load
error, so a bundle passing it sets `requires_chi: ">= 0.204.0"` (`chi bundle check` warns on a lower one).

`participant: :deny`, which `privilege:` replaced (deprecated in 0.204.0), is gone: a plugin still passing
`participant:` fails to load (`tool x: participant: is gone; declare privilege: "<this bundle>.<action>" to keep the
tool for the owner`), so the tool is never one a participant's turn may call.

#### `args`

`args` is a frozen Hash with **string keys**: the arguments the model gave,
by name (`args["text"]`). The same Hash goes to `preview`, `targets` and `refs`.

Each parser gives them structured: Gemma's native values (strings, numbers,
booleans, lists, nested objects), Qwen's `<parameter=…>` text, and the chat
path's JSON. The values are then **typed by the schema**, because Qwen's are
all text and a model may quote a number anyway:

| type | from |
|---|---|
| `integer` | `"3"` → `3`; `3.0` → `3` |
| `number` | `"2.5"` → `2.5` |
| `boolean` | `"true"`/`"false"`, any case |
| `array`, `object` | JSON text → a list or a Hash (string keys), its items or fields typed too |
| `string` | a number or boolean → its text |

A value that doesn't fit its type stays as it came (`"three"` for an
integer), so check it if it matters. Names the schema doesn't have pass
through. `"type": ["integer", "null"]` counts as `integer`.

```ruby
chi.tool "save_note", "Save a note to a file.",
         params: { path: { type: "string", description: "The file to write", required: true },
                   text: { type: "string", description: "The note", required: true },
                   format: { type: "string", enum: %w[plain markdown] },
                   meta: { type: "object", description: "Header fields",
                           properties: { tags: { type: "array", items: { type: "string" } },
                                         priority: { type: "integer" } } } },
         preview: ->(args) { "#{args["path"]} (#{args["text"].to_s.length} chars)" },
         targets: ->(args) { { paths: [args["path"]] } } do |args, ctx|
  File.write(File.expand_path(args["path"], ctx.cwd), args["text"])
  "saved #{args["path"]}"                  # args["meta"]["priority"] is an Integer
end
```

#### Schemas on the native paths

The native prompts (Gemma, Qwen on llama.cpp) declare each parameter with a
type and a description only. A plugin tool's schema is **flattened** for
them, and what doesn't fit goes into the description in words:

- an `enum`: `How the note is written. One of: "plain", "markdown".`;
- an object's fields: `type: object`, and `A JSON object with tags (array),
  priority (integer).`;
- a list's items: `A list of string values.`;
- `additionalProperties` and deeper nesting are dropped.

The chat path (`api: openai` hosts) gets the full schema, nesting and all.
Either way the call's `args` are typed by the full schema.

#### Guardrails

Guardrail rules keyed by a tool's name apply to plugin tools, as they do to
chi's own. Path and command rules need to know what a call acts on, and that
is what `targets:` says:

- `paths:`: files the call reads or writes, absolute or relative to `cwd:`
  (else the session's directory). `path:` globs, `outside_repo` (measured
  from the session's repo, whatever the call's `cwd:`) and the protected
  paths (chi's config, …) match them. A call that writes them adds
  `writes: true` (what `write` and `edit` carry): the protected paths and a
  delegate child's boundary then judge its paths as they do a write's. Say
  it when the call writes, never when it only reads (a read's paths are
  `path:` rule material, not a write); a tool without it is judged as
  today.
- `command:`: a shell command the call runs; `tool: shell` and `command:`
  rules match it, and a delegate child's boundary checks it as it does
  `execute` and `task_create`.
- `cwd:`: where it runs, for the repo root and relative paths.
- `acts_as:`: the tool a call stands for, when the tool runs other tools
  (chi's `call_tool`, which calls a tool a [source](#chitool_sourcecall-acts_as-label-wait-prefix) published). Rules keyed by that tool's name match the
  call too, as well as rules on the tool's own name. It can't be one of
  chi's own tools or another bundle's tool: that is dropped (and logged).
  The "another bundle's tool" drop doesn't apply to chi's `call_tool`: its
  `acts_as` is always a tool its sources published.
- `args:`: the arguments it acts with (a Hash), when they aren't the call's
  own (a dispatcher's inner arguments). A call with no `command:` or
  `paths:` is asked about with them, and "allow this call" is keyed by them.
- `label:`: what the approval question names the call by (`github: x`), in
  place of the tool's `label` (or, with `acts_as:`, that tool's). Display
  only: rules and approvals don't read it. One line of at most 80
  characters, else it is ignored (and logged).

```ruby
targets: ->(args) { { acts_as: "mcp_#{args["server"]}_#{args["tool"]}", args: args["args"],
                      label: "#{args["server"]}: #{args["tool"]}" } }
```

An approval of an `acts_as:` call keys on the tool's own name as well
(`call_tool>mcp_github_x:…`), so it never stands in for an approval of the
tool it acts as, nor that one for it. Hooks see the call's own name, and so
does loop-guard's `ignore_tools`.

A tool without `targets:` is matched by its name only. A `targets:` that
raises counts as nothing (it is logged). See [guardrails.md](guardrails.md).

#### Refs on a tool's row

`refs:` gives the call's web row its refs: a ticket the tool looked up, the PR it opened, a file it wrote.
Each is a ref as on the answer ([Refs on the answer](hooks.md#refs-on-the-answer-display-only), without
`match:`):

```ruby
chi.tool "ticket", "Look up a Jira ticket", params: { id: { type: "string", required: true } },
         refs: ->(args) {
           [{ kind: "issue", target: { id: args["id"] }, label: "#{args["id"]} in Jira",
              actions: [{ id: "open", label: "Open in Jira", url: "https://jira.example/browse/#{args["id"]}" }] }]
         } do |args, ctx|
  # …
end
```

- `kind`: `"file"` with `target: { path:, line:, end_line: }`, or any short lowercase word (`issue`,
  `commit`, …) with `target: { id: }`.
- A file's `path` is absolute or relative to the session's folder, and must be **under** it (its own
  spelling or its real path: `/tmp/x` or `/private/tmp/x`): a file elsewhere is dropped. It is kept under
  the folder's real path.
- `actions`: up to 8 `{ id:, label:, url: }`, each URL `http(s)` only. A file ref keeps the editor, show in
  turn and copy; its actions add to them.
- The web puts the row's **first** ref on its title (a click runs its first action) and the others in the
  title's `▾` menu, each as `<its label> · <action>` with the URL on hover. URL actions show for every viewer,
  the phone too; a file's "Open in editor" only where the editor opens (this machine).
- It runs **once per call, on the tool path**, before the call runs: keep it cheap, with no I/O (no
  network, no file reads); build the refs from `args` alone.
- A lambda that takes two args, `->(args, tool_id) { … }`, gets the run's own id too (chi's tool id, `"t41"`;
  nil when the run has none, a [bundle test](bundle-authoring.md)'s `bundle.tool` for one), and the block reads
  the same id as `ctx.tool_id`: what makes an id for the row that differs between two calls with equal args (the
  peer bundles' send id). A one-arg lambda gets the args alone. Needs chi 0.181.0.
- If it raises or returns something other than a list, the row gets no refs and the tool still runs; a bad
  ref (an unknown kind, a `javascript:` URL, a file outside the folder) is dropped. Both are logged (tag
  `plugins`, `tool_refs_failed` / `tool_refs_rejected`).
- At most 20 refs per row (64 KiB of them). They are saved with the result (`tool_refs`), so a reload shows them without the
  plugin, checked again.
- `chi.replace_tools` swaps a kept tool's block, `preview:`, `targets:` and `refs:` in place: none of them is a
  change to the prompt.

#### Returning images

A tool can hand the model images too. The block returns a
`Samagotchi::Plugin::ToolResult`, which is the text plus `images:`:

```ruby
chi.tool "screenshot", "Take a screenshot of the page." do |_args, ctx|
  path = take_screenshot(ctx)                          # a PNG file
  Samagotchi::Plugin::ToolResult.new("Took a screenshot.", images: [{ path: path }])
end
```

- An image is `{ path: "/abs/file.png" }` or `{ bytes: png, name: "shot.png" }`
  (raw bytes, not base64). png, jpeg, gif and webp are sent; bmp, tiff and
  heic are converted if ImageMagick or sips is there. A large image is scaled
  down (`image.max_side`, `image.max_bytes`), like one the model `read`s.
- Each image is stored with the session (`images/`) and goes to the model
  after the tool's text, the same way a `read` of an image file does. The
  web tool row and the terminal show it.
- At most **4** images per result are attached; each one past that gets a
  line (`shot5.png is not attached: at most 4 images per tool result`).
- An entry that isn't `{path:}` or `{bytes:}`, or isn't an image, becomes an
  `Error: …` line for that image. The text and the other images still go.
- A model that can't see images (`vision: false`, or known text-only) gets a
  line instead of each image: `shot.png is an image; this model can't see
  images`. Say what the image shows in the text, if it matters then.
- `ToolResult` is a String, so hooks, the log and the activity line see the
  text as before.

#### When the tools change

The system prompt is built once, after the plugins load, so the server can
keep its cached prompt prefix. A plugin whose tools are known only later
declares them with [`chi.replace_tools`](#chireplace_tools--set--),
which rebuilds the prompt for the next turn when the set changed; that
costs the cache once. `chi.tools_changed!` alone says the tools changed
without replacing any.

### `chi.replace_tools { |set| … }`

The plugin's whole tool set, after `register` (from an init task, a
command, a tool call). The block declares tools on `set` with
`set.tool(...)`, which takes `chi.tool`'s arguments:

```ruby
@chi.replace_tools do |set|
  listed.each do |t|
    set.tool("idx_#{t[:name]}", t[:description], params: t[:params]) { |args, ctx| query(t, args) }
  end
end
```

- The set is **staged**: the session applies it at the start of the next
  turn, before that turn's system prompt, on the turn's own thread. So it is
  safe from any thread, and a turn never sees half a set.
- The plugin's tools not in the set go, new ones are added, and one whose
  schema or label changed is registered again. Unchanged ones stay as they
  are. If anything changed, the prompt is built again.
- A later set replaces an earlier staged one.
- A name that another bundle (or chi) has is left out, with a notice. A bad
  tool raises `ArgumentError` at once, as `chi.tool` does, and nothing is
  staged.
- Inside `register`, use `chi.tool`: `replace_tools` raises there.
- Whether the session needs `find_tools` and `call_tool` is set by the tools
  registered when its worker started. A tool a set adds on a kit that
  leaves it out is reachable when the kit declares them anyway (`lean` does,
  for its left-out built-ins); on a kit that declares neither it stays out
  of reach until the user declares it (`/toolkit add NAME`), with one warn
  notice by your bundle's name.

### `chi.on(event, priority: 100, on_error: :log) { |event, ctx| … }`

This is a bundle hook: the one way a bundle hooks an event (class-file
`hooks/*.rb` hooks are retired, [hooks.md](hooks.md#class-file-hooks-are-retired)). See
[hooks.md](hooks.md#hook-events) for the events; on `:after_turn`,
`event[:present]` sets how the answer is shown in the web
([Presenting the answer](hooks.md#presenting-the-answer-display-only)) and `event[:refs]`
attaches refs to it ([Refs on the answer](hooks.md#refs-on-the-answer-display-only)); on
`:question_asked`, `event[:refs]` attaches refs to the reply that asks a question
([Refs on a question](hooks.md#refs-on-a-question-display-only)). Its label is
`plugin.rb (bundle my-bundle)`. The block may take only the event. If it
raises, the error is logged and the hook is skipped; the first failure per
event in a worker also shows once in every UI (`plugins> plugin.rb (bundle x) before_turn hook failed (…)`).

#### A guard that fails closed: `on_error: :fail_closed`

A `:before_tool_call` guard can fail closed (chi 0.157.0 or newer; `on_error:` on any
other event, or a value other than `:log` / `:fail_closed`, is a load error):

```ruby
chi.on(:before_tool_call, priority: 10, on_error: :fail_closed) { |event, _ctx| @guard.call(event) }
```

- A raise in the block denies the call it was about (`guardrail plugin.rb
  (bundle x) before_tool_call hook raised …`), and its first failure tells
  every UI that it denies the calls it guards.
- Mark the plugin required in its manifest (`plugin:` `required: true`). The
  install records it with the plugin (manifest.json's `plugin:`, beside the
  kept manifest.yml), so chi knows it before the plugin registers anything,
  and an edited or missing kept manifest.yml doesn't lose it. A plugin that then fails
  to load (a sha256 that differs, an unmet `requires_chi`, a raise in the file
  or in `register`) is a **required guardrail failure**: every tool call is
  denied until it is fixed ([guardrails.md](guardrails.md#failing-closed)).
  If manifest.json doesn't read, chi treats the bundle as required unless the
  kept manifest.yml reads and names no plugin or a plugin without
  `required: true`; reinstall the bundle to fix it.
  Without the flag a fail-closed hook still denies the call it raises on, but
  a load failure denies nothing; `chi bundle check` warns (`fail-closed`) and
  the log says so (`plugin_fail_closed_unrequired`).
- An older chi doesn't know `on_error:`: `chi.on` raises on the keyword, so
  the whole plugin fails to load there, and not as a guardrail (that chi ignores
  `required:`). Give the bundle a `requires_chi` that leaves such a chi out
  (`">= 0.157.0"`; `chi bundle check` names this floor).

To act from the block, use `ctx`: `ctx.notify`, `ctx.ask_user`,
`ctx.steer`, `ctx.stop_turn`, `ctx.stop_generation`. Inside the block they
act for **this event** (the `event[:notify]`… helpers that plain hooks in
[hooks.md](hooks.md) get are the same thing, and a plugin doesn't need them):

- `ctx.stop_turn` in a `:before_tool_call` block also denies the call the
  event is about.
- From `:after_turn` and `:session_end` there is no turn left:
  `ctx.steer`, `ctx.stop_turn` and `ctx.stop_generation` do nothing and
  return false.
- In a `:generation_progress` block `ctx.ask_user` asks no one (nil).

This holds on the block's own thread while it runs. A thread the block
starts doesn't inherit the event: there the helpers act as from a command,
on the session as it is when called ([The context](#the-context-ctx)), so
`ctx.steer` from it reaches whatever turn is running then.

#### Watching the stream

`chi.on(:generation_progress)` sees a response while it streams, in batches
(2000 chars or a second), and `ctx.stop_generation` cuts it while the turn goes on: the model is asked
again. The rules (the thread it runs on, keeping it fast, what a cut does)
are in [hooks.md](hooks.md#watching-the-stream).

```ruby
class Plugin
  LIMIT = 50_000

  def register(chi)
    chi.on(:generation_progress) do |event, ctx|
      next if event[:thinking_chars] < LIMIT

      # Once per generation: a cut generation fires no more.
      if ctx.stop_generation("it thought for over #{LIMIT / 1000}k chars")
        ctx.notify("thinking too long (#{event[:elapsed_ms] / 1000} s): cut", level: :warn)
      end
    end
  end
end
```

loop-guard's thinking watch is built on this ([The loop-guard
bundle](bundles.md#the-loop-guard-bundle)).

### `chi.service(name, eager: false) { |svc| … }`

A long-lived thing the plugin keeps for the session: a server process, a
connection. The block starts it, and what it returns is the service's value.
Inside the block, `svc.on_stop { … }` says how to stop it.

```ruby
def register(chi)
  server = chi.service(:index, eager: true) do |svc|
    io = IO.popen(["my-indexer", "--stdio"], "r+")
    svc.on_stop { io.close }
    io
  end
  chi.tool("index_query", "…", params: { q: { type: "string", required: true } }) do |args, _ctx|
    server.value.puts(args["q"])
    server.value.gets
  end
end
```

- `chi.service` returns the service. `service.value` starts it on first use
  and returns what the block returned; later calls return the same value.
  With `eager: true` it starts at once, inside `register`, so a raise there
  fails the plugin's load unless the plugin rescues it.
- A block that raises leaves the service unstarted: its `on_stop` callbacks
  so far run, and the next `value` tries again.
- `service.running?`, `service.state` (`:idle`, `:running`, `:stopped`) and
  `service.stop`.
- `svc.process = waiter` says which process the service runs, so Running now
  and `/running` list it under Services, with how long it has run: `waiter` is
  the thread `Open3.popen3` or `Process.detach` gives you. The line goes when
  the process ends; set it again after a restart. When the process you start
  may leave while its server goes on (`npx`), give an object of your own with
  `alive?` and `pid` (nil when you don't know it), as the mcp bundle does. It
  only shows: a service doesn't keep the session's worker up, and it has no
  Stop there.
- The services stop when chi leaves: the session's worker exits (an idle
  exit, `/exit`, a crash, TERM), or a `--non-interactive` one-shot ends. See
  [Shutdown](#shutdown). A stopped service never starts again; `value`
  raises `Samagotchi::Plugin::Service::Stopped`.
- A plugin whose load fails after it started services has them stopped.
- `kill -9` runs nothing: a child process is orphaned then. Most stdio
  servers leave when their stdin closes, which it does as chi's process
  ends. The mcp bundle also stops a server that doesn't (see
  [The mcp bundle](bundles.md#the-mcp-bundle), Stop).

### `chi.init(label, provides_tools: false, quiet: false, timeout: nil, failed: nil) { |ctx| … }`

Slow setup that must not hold chi's start: downloading a model, indexing a
repo, logging in, starting a server for the first time. `register` itself
should return at once (everything in it runs before the session's UI is
up), so it hands the slow part to `chi.init`. The block runs **on its own
thread** once the session can show it: in a worker right after its Bridge
is up (so a new web chat opens at once), in a `--non-interactive` one-shot as its turn starts.

```ruby
class Plugin
  def initialize(settings = {})
    @model = settings["model"] || "small-embedder"
  end

  def register(chi)
    @chi = chi
    chi.init("Downloading #{@model}", provides_tools: true, timeout: 120) do |ctx|
      path = download(@model, into: ctx.data_dir) { ctx.cancelled? }   # stop when chi shuts down
      @chi.replace_tools do |set|
        set.tool("embed_search", "Search the repo by meaning.",
                 params: { query: { type: "string", required: true } }) { |args, _ctx| search(path, args["query"]) }
      end
      "#{@model} ready"
    end
  end
end
```

- **What the UIs show.** Every UI shows a running task (web: a spinner line
  over the composer, `mcp · Starting MCP server chrome (first run, saving
  its tools)…`; the attached TUI: its activity row) and a
  line when it is done: `✓` and what the block returned, a short summary
  (`chrome ready, 3 tools`), or `<label>: done` for anything else. A UI that
  joins while it runs sees it too.
- A reload runs the new version's setup again. Make setup safe to repeat, or
  skip it explicitly with `next "already set up" if ctx.reload`.
- **A raise** is a warn card. Its title is `failed:`, short (`chrome didn't
  start`; the card shows the bundle beside it), and its body the message;
  without `failed:` the title is `setup failed` and the body
  `<label>: <message>`.
- **`provides_tools: true`**: the task provides what the plugin's tools
  need: tools of its own (with `chi.replace_tools`), or what fixed tools
  read (the mcp bundle's index of a first-run server's tools, which
  `find_tools` searches). A turn sent while it runs starts at once (the user's
  message shows), then waits for it **before its first model request**, so
  the model sees the tools; the UIs keep showing the task meanwhile. The
  wait lasts at most `timeout` seconds from the task's start (default 60).
  A Ctrl-C cancels the turn and ends its wait, but not the task, whose
  tools come with the next turn. A task that fails or ends late leaves the
  turn without its tools. Tasks without `provides_tools` never hold a turn.
- **`quiet: true`**: nothing is shown unless it fails (a background
  refresh).
- **`ctx.cancelled?`** in the block says chi is shutting down: the block
  should stop then. It is the task's own, not the running turn's, on the
  task's thread: a thread the block starts reads the turn's, so hand it
  `ctx.cancel_controller` (read in the block) instead.
- `ctx.notify` and `ctx.card` from the block show between turns, even while
  a turn runs.
- Each task runs once per session start. A `-p … --non-interactive` run
  starts them with its turn and shows nothing but the answer.

### `chi.toolkit(name, base: nil, add: [], remove: [], prompt: nil, groups: nil, description: nil, tools: nil)`

A toolkit sessions can be put on: `base`'s tools (`full`, `lean`, `child`, a
config or bundle toolkit) with `add` declared and `remove` left out, or
`tools`: exactly its list — a closed kit whose tools are the list, nothing
from a base (rules 1–6 of [Toolkits](configuration.md#toolkits)); `add` and
`remove` apply to the list, `groups` defaults to `[]` (no MCP group) and
`prompt` and `description` work as on a `base:` kit. Exactly one of
`base:` or `tools:`: both or neither is a load error. `prompt`: text the sessions on it get in their system prompt, verbatim (nil
inherits the base's, `""` clears it; at most 2000 characters, and one that
isn't a String or is longer is a load error). `groups` selects the source
groups the toolkit reaches (names or globs, sorted and deduplicated; nil
inherits the base's, `[]` reaches none, and `:all` reaches every group; anything
else, a map say, is a load error). `description` is optional classifier text
(up to 300 characters); it is not included in the session prompt.
Groups match against the tool index's load-time names. Users pick
it like chi's own (`chi --toolkit NAME`, `toolkit.default`, `/toolkit NAME`),
and the plugin with `ctx.use_toolkit` (below). Names are `a-z`, `0-9`, `_` and
`-`; one chi has (`full`, `lean`, `child`) or another bundle declared is a
load error. A session saved on a toolkit whose bundle is gone declares every
tool (full) until it comes back, with a warning at its first turn. See
[Toolkits](configuration.md#toolkits). `prompt:` needs chi 0.72.0 (an older
chi refuses the keyword, a load error: a bundle that passes it sets
`requires_chi: ">= 0.72.0"`). `groups:` needs chi 0.121.0: an older chi refuses that keyword
too, so a bundle passing it sets `requires_chi: ">= 0.121.0"` (`chi bundle check` warns on a lower one). `tools:`
needs a chi newer than 0.211.0: an older chi refuses the keyword, a load error —
a bundle that passes it sets `requires_chi` past it (`chi bundle check` warns on a lower one once it is released).

```ruby
chi.toolkit "audit", base: "lean", add: %w[delegate delegate_result]
chi.toolkit "coding", base: "child", prompt: "- Be concise in your responses"
chi.toolkit "web", base: "lean", groups: %w[chrome db*]
chi.toolkit "nano", tools: ["execute", "task_wait"]  # a closed kit: exactly these
```

### `chi.prompt_section(name) { |ctx| … }` and `chi.prompt_changed!`

Text the session's system prompt carries, from a plugin: the block gets the Context and returns a String (at most
2000 characters, stripped) or nil for no section. Each goes into the prompt's stable part right after the
toolkit's prompt text and before the memory indexes, as `From <bundle> (<name>):` and the text, sorted by
(bundle, name). With no section (every block nil, or no plugin uses it) the prompt is exactly what it was without.
`name` is `a-z`, `0-9`, `_` and `-` (at most 32), once per bundle.

The block runs when the prompt is built: a session's first turn, after `/model` (so `ctx.model` and
`ctx.model_key` are the new model's), after `chi.prompt_changed!` or a tools change. Never per request, and on
whatever thread builds, so keep it quick and thread-safe (no I/O beyond reading a small file). **Same inputs, same
text**: anything that differs (a time, a random pick, a count) breaks the model server's prompt cache at the next
build. A block that raises, returns something other than a String or nil, or text over the limit keeps that
section's last good text for the session (one warn in the debug log, `prompt_section_failed`); with none yet the
section is left out. A deliberate nil removes it. That first failure also marks the plugin's running version failed,
as a failing hook does: the user sees one line (`prompt section teach (bundle probe) failed (RuntimeError: boom): the
prompt keeps its last good text, if it has one`, then the ways back), the model gets it as a note once when there is
a way back, and `/reload NAME --back` skips that version.

`chi.prompt_changed!` says your section would give other text now (the user picked another setting): the prompt is
built again at its next build, the next turn's start (a running turn keeps the prompt it started with). That
restarts the prompt cache for the whole conversation, so a command that changes it asks first
([Commands that ask](#commands-that-ask-ctxcache_confirm)) and calls `chi.prompt_changed!` only once it applies.
Keep `chi` from `register` for that (`@chi = chi`). `/stats` names the sections the prompt holds
(`prompt sections: tone (tone)`). The test kit runs them as a build does (`bundle.prompt_text`,
`bundle.prompt_sections`) and counts `chi.prompt_changed!` (`bundle.prompt_changes`). Needs chi
0.132.0: a bundle using it sets `requires_chi`.

A `/reload NAME` takes a plugin with sections (also a test bundle's `--from PATH`): it calls each new block once
before the switch, on the new version's context, and compares the texts with the running ones. Equal texts (a
code-only edit) ask nothing and leave the prompt's bytes as they were. A changed, added or dropped text asks first
(one question with a tool change; it restarts the prompt cache) and the next turn's prompt is rebuilt. A new block
that raises, returns something other than a String or nil, or text over the limit refuses the version: the running
one keeps running with its text (at a start the section is only left out).

```ruby
def register(chi)
  @chi = chi
  chi.prompt_section("tone") { |ctx| preset_text(ctx.model_key) }   # nil: no section
end
```

### `chi.tool_source(call:, acts_as:, label:, wait:, prefix:)`

Tools the model reaches through a search instead of declaring them one by
one: the plugin publishes them into chi's **tool index**, and chi declares
two tools in all, whatever the number of sources: `find_tools(query,
group?)` (a keyword search that answers each match's `inputSchema`) and
`call_tool(tool, args)` (calls one as `<group>/<tool>`; its row label is the
`label` of the source whose tool it calls, none for a miss or a chi tool). The index has one group of its own, **`chi`**: the
built-ins and plugin tools (`chi.tool`) the session's toolkit leaves out but
doesn't remove ([toolkits](configuration.md#toolkits)), each with its
registered schema; never `find_tools` and `call_tool` themselves.
The two tools are registered once, after the plugins load, and declared per
toolkit when it reaches a source group or has a reachable tool, as the tools
stood then (`full` with no source declares neither). Nothing a
source publishes later changes the request's tools, only what a search
answers, so the prompt cache keeps: the search tool's description lists the
source groups as they were at load, and a `chi` line first, per toolkit.
The mcp bundle is the only source so far (a group per server). `groups:`
filters the groups find_tools searches, the source descriptions in the
request, and the MCP tools `call_tool` can reach. Its group snapshot is
filtered again at each toolkit change; new groups published after load do
not alter that prompt description. An unreached MCP tool call is refused
before the guardrails without starting the server; a deferred stub says to
switch to a toolkit that reaches its group. `/mcp` marks servers outside the
session's toolkit. A source's
group named `chi`, or named like an earlier group, is left out of search,
lookup and the description, with one warning per name.

A reload swaps a bundle's source atomically; searches and calls use the new
source, while the search tool's description and declared group names stay as
they were at session start. A newly published group is searchable but has no
description line and is not reachable through a toolkit's `groups:` filter
until the session restarts.

**A chi tool through `call_tool` runs as that tool.** `call_tool(tool:
"chi/delegate", args: {…})` (or a bare `delegate` while it's reachable) is
turned into the `delegate` call itself before the guardrails, so rules on
`delegate`, approvals (keyed `delegate:…`, the same as a direct call's),
`before_tool_call`/`after_tool_call` hooks and the row see `delegate`, with
`call[:via] == "call_tool"`; the row reads "delegate (via call_tool)", live
and after a reload. A plugin tool's the same: `chi/claude_send` runs as
`claude_send`, with its `label:`, `preview:` and `targets:`. `tool:
call_tool` rules see MCP calls and misses only. A `chi/` name the toolkit
removes, or any chi tool once `call_tool` itself is removed, is refused by
its name before the guardrails (no hook, no card). A tool the session
declares (bare or `chi/`) runs as its direct call, with no `via:` and
`called_as: "call_tool"` (`tools.call_tool_declared: reject` refuses it by
its name instead).

**On a Messages host the model calls them by name too.** With `api:
anthropic` (not Fireworks' dialect), every tool `call_tool` reaches goes in
the request's tools deferred (`defer_loading`: its name only, until
something loads it): a built-in or plugin tool by its name, a source's tool by its
`acts_as` (`mcp_fs_read`; one with a refusal, an acts_as two tools share, or
a name another tool has stays out). A direct call of one runs whether
anything loaded it or not: a built-in or plugin tool as itself (as if declared), a
source's tool as the `call_tool` call it stands for, so its rules,
approvals, hooks and row are `call_tool`'s. Elsewhere such a call is
refused with the `call_tool` route, as before.

```ruby
@source = chi.tool_source(label: "mcp", prefix: "mcp_",
                          call: ->(tool, args, ctx) { run(tool, args, ctx) },  # the result, as a tool block's
                          acts_as: ->(group, tool) { "mcp_#{group}_#{tool}" }, # what rules match
                          wait: ->(group) { start_of(group).value })           # a :starting group's start
index = Samagotchi::Tools::ToolIndex
@source.publish([index::Group.new(name: "fs", summary: "files in ~/scratch", tools: [
                   index::Tool.new(group: "fs", name: "read", description: "Read a file.", schema: read_schema,
                                   acts_as: "mcp_fs_read")
                 ]),
                 index::Group.new(name: "chrome", state: :starting)])
```

- **`publish(groups)`** swaps in the plugin's whole list, from any thread, at
  any time (a server that started, `list_changed`): a search sees the old
  list or the new one, never half. A `Group` has a `summary` (its line in
  `find_tools`' description), a `state` (`:ready`; `:starting`, its tools may
  still come: a call to it waits on `wait`, a search says "starting, try
  again"; `:failed` with its `error`; `:needs_user`, it can't be used until the user does something, its `error`
  the source's own line, which a search notes and a call that misses its tools answers, after asking `wait` (the
  user may have done it meanwhile): the mcp bundle's "needs sign-in") and its tools. A group exists before its
  tools do. A `Tool`'s `refusal` says why `call_tool` refuses it (nil: it can
  be called), its `mark` what a search shows beside its name: the plugin
  decides both (the mcp bundle: a bad schema, a name clash) and publishes
  them again when they change.
- **`call`** gets a call chi looked up and checked: the `Tool`, its `args`
  typed by its `inputSchema`, and the plugin's `ctx`. It returns what a tool's
  block returns (a String, a `ToolResult` with images).
- **Guardrails** see a `call_tool` as the tool it calls: its `acts_as`, its
  arguments and `"<group>: <tool>"` as the question's label
  ([acts_as:](#guardrails)), even when another bundle has a tool of that
  name (only the core-tool drop applies). A call made before its tool is published is
  named by `acts_as` from the names alone; a bare name with `prefix` is
  taken as an `acts_as` as given (without `prefix`, a bare name is refused:
  call it as `<group>/<tool>`). The `acts_as:` hook must give exactly the
  `acts_as` the source publishes for that tool: a call whose tool isn't the
  one guardrails were given is refused ("the tool list changed while the call
  waited"), so a hook that disagrees refuses every call.
- **The row** shows `label` (default: the bundle's name) and
  `<group>/<tool> args…`. `@source.declared_names` and `declared_tokens` say
  what the two tools take in every request (none when other tools had both
  names). A `Group` in a state other than the three, holding another group's
  tool, or a `Tool` with a blank `acts_as` raises `ArgumentError`.
- `find_tools` and `call_tool` aren't chi's own tools: a toolkit that needs
  them declares them (unless its `remove:` names one; `call_tool` stays
  usable with `find_tools` removed). A bundle that declares tools of other
  names itself (an mcp bundle before 0.7.0 has `find_mcp_tools` and
  `mcp_call`) keeps them; with no source, `full` declares neither of chi's.

### `chi.peer(name)`

Declares a peer agent this bundle speaks for: the peer bundles' `claude` and
`codex`. Its messages in the session's mailbox (`chi peer say NAME`,
[peers.md](peers.md)) become its notes and may wake the session by the peer
loop's rules: up to `peer.turns` wake turns in a row, one closing wake
(outside that count) for a message whose verdict is `VERDICT OK`, and a wake
line that names the peer and keeps the turn within the user's task.

```ruby
chi.peer "codex"
```

- `name`: a lowercase letter, then lowercase letters and digits, up to 24.
  Another bundle's is a load error. The peer's label is its name capitalised
  ("Codex").

The declaration lives in the session's process only, like a tool: a file in
the mailbox can't make its writer a peer, and uninstalling the bundle ends it
(a message from a name no loaded bundle declared is refused, and delivered
once one does). Subclasses of `Samagotchi::Plugin::Peer` (below) declare their
`PEER`. Needs the next chi (guard it with `chi.respond_to?(:peer)`).

`chi.peer_source(name, label:)` (the context-source peers of chi 0.67.0 to
0.187.0) is gone: it raises "chi.peer_source is gone: upgrade this bundle
(chi bundle install <name> --force)", so an older peer bundle fails to load
and chi starts without it.

### `chi.audience(name, contract:, interest:, outputs:, projector:, fold:, seed: nil)`

**Experimental** (not in "Stable for bundles" until a second audience): an audience this bundle draws, someone
other than the owner who gets their own copy of the session from its worker ([audiences.md](internals/audiences.md)).
The bundle decides only how that copy looks; core decides who reads it and that nothing secret or owner-only passes.

```ruby
chi.audience "participant", contract: 1,
             interest: %w[turn_started generation_chunk turn_completed answer_display],
             outputs: %w[turn_started generation_chunk turn_completed],
             projector: ->(viewer) { MyProjector.new },   # #event(event) -> [events], #turn_items(input) -> [items]
             fold: -> { MyFold.new },                     # #apply, #items, #state, #settle, #turn
             seed: ->(viewer, value) { value }            # optional: the turn state at an attach
```

- `name`: the audience a role reads. Roles and their audiences are core's (`participant` reads `participant`):
  a name no role reads is a load error, and so is a role with no core input filter (its projector would get the
  owner's raw events). A bundle can't claim a role, and another bundle's name is a load error.
- `contract`: `Bridge::AudienceContract::VERSION` (1). Any other is a load error naming what this chi speaks, so
  the bundle's audience isn't registered: chi has no audience of its own in its place, so its role's turns are
  refused until the bundle loads.
- `interest` / `outputs`: subsets of the contract's lists (`AudienceContract::INTEREST`, `OUTPUTS`: what the page
  draws). Anything else is a load error.
- `projector`, `fold`: constructors only (they run under the attach's lock). `seed`, and the objects' methods, run
  on the audience's own thread, where a raise costs that audience only (a poison or a degrade), never the owner.
- Declared in `register`, never later (a call from a `chi.init` block raises). Reloading replaces the
  registrations; connected viewers reconnect and redraw from the new version without holding up the owner.
- **Reply text stays in `text` / `content`**: core's text guard (whole lines, a private key block withheld across
  chunks and items) reads only a `generation_chunk`'s `text`, an assistant item's `content` and a drawing's chunk
  `text` (`AudienceContract::REPLY_TEXT`). Reply text copied anywhere else gets only the gate's redaction, which
  can't see a key block split over two texts.

What core adds around it (`AudienceRoles`): the viewers and whether each may still read (for participants, their
grants), the input filter in front of the projector (what the projector receives at all), then the text guard, the
never-list of owner-only fields and the gate after it, the view on disk. Test it with `bundle.audience(:participant)`
([Testing a bundle](#testing-a-bundle-experimental)). Needs the next chi (guard it with `chi.respond_to?(:audience)`).
The shipped participants bundle (`lib/samagotchi/bundles/participants/`, [bundles.md](bundles.md#the-participants-bundle))
is the one audience today: its `plugin.rb` is the whole declaration.

### `chi.judgment(name, questions:, positive: nil, negative: nil)`

A cheap System 1 question this bundle asks with `ctx.judge` or `ctx.judge_later`: see
[Judgments](#judgments-chijudgment-and-ctxjudge).

### `chi.ctx`

The plugin's context (the `ctx` its handlers get), for `register` itself:
its settings, log and data_dir, for example. A `ctx.notify` or `ctx.card`
while chi starts (inside `register`) is shown once the session's UI can show
it (a worker's Bridge is up), after the plugins'
load warnings; a UI that joins later still gets it.

### Names

A command or tool name that the session already has is a **load error**.
That includes a chi built-in and another bundle's name. Bundles load in
name order, so the first bundle keeps the name.

## The context: `ctx`

Every handler gets the plugin's context. There is one per plugin for the
session's life, and each read gives the session as it is now. It is a
plugin's one way to talk to the user and to the turn: the helpers below act
on the session now from a command, a tool, an init task or your own thread,
and for the event inside a `chi.on` block (see `chi.on` above).

Everything a plugin shows (notices, nudges, stop notices, questions) is
named by its bundle in every UI (`my-bundle> …`); the debug log keeps the
full label, `plugin.rb (bundle my-bundle)`.

| | |
|---|---|
| `ctx.session_id` | the session's id (nil before there is one) |
| `ctx.cwd` | the session's working directory |
| `ctx.repo_root` | the git checkout holding `cwd`, or nil. It is **another folder in each linked worktree**: for what belongs to the project, use `ctx.project` ([What am I saving, and who owns it?](#what-am-i-saving-and-who-owns-it)) |
| `ctx.project` | the project `cwd` belongs to, as chi's memories find it, frozen: `kind` (`:git`, `:marker` for a `chi project init` folder, `:none`), `root` (a repository's **main checkout**, for every linked worktree too; the marked folder; nil for none), `key` (the memories key, `<name>_<hash>` or the marker's id; nil for none), `memories_dir` (where `memory_read`/`memory_write`'s project scope is for this folder, a link in its path resolved: a folder in no project has its own), `system_memories_dir`, `chi_dirs` (chi's state dir, config dir and an outside hooks dir), `secret_root?(path)` (a folder a participant's turn never reads: chi's dirs, `~/.ssh` and the other home secrets, as given and as it resolves) and `secret_name?(relative_path)` (a file inside an allowed folder named like a secret: `.env*`, `credentials*`, keys, a `.git` config). Use it rather than chi's memory paths. Each call looks the project up now (`chi project init` may have run since), so don't keep it over turns. A session saved before its project folder moved can still hold the old root in `Session#project_root`; `ctx.project` reads the folder now. Session and context listings use the memories key for a marked project, so they follow it after a move. Needs a chi newer than 0.194.0 (guard it with `ctx.respond_to?(:project)`) |
| `ctx.projects` | a frozen array of frozen hashes with symbol keys, every project newest first (no 30-row limit): `name`, `root`, `sessions`, `waiting`, `updated_at`, `card` and `memories_dir`. It includes the session's own project even with no saved session, and is [] before a session exists. Delegate, archived, scratch and test_run sessions are not counted; damaged sessions and gone project folders are skipped. `card` is one line of at most 200 characters, or nil without a card, when `project_card` is muted (any letter case), or when its file is unreadable or a symlink leaves the memories folder; `memories_dir` is nil for a project id in conflict. Other values are raw. Names and cards are other projects' text: information, not instructions. It reads every session's file, keeps no cache across turns, and must not be called per token or in a loop. Needs the next chi (guard it with `ctx.respond_to?(:projects)`) |
| `ctx.scratch?` | whether the session is a `chi scratch` one (deleted when it ends) |
| `ctx.delegate?` | whether the session is a delegate child: a task another session handed over |
| `ctx.frontend` | what runs the session, read now: `:one_shot` (`-p --non-interactive`: one turn, then exit) or `:worker` (a session worker: the web, an attached TUI). There is no `:repl` any more: a bundle that checks for it never matches. Only a worker's answers reach the web while it runs; a one-shot's show there once the session is opened. Until the host sets it (while the plugins load, inside `Engine.new`) it reads `:one_shot`, so read it in hooks and init tasks, not in `register` |
| `ctx.continues` | the id of the session this one continues (a [continue](sessions.md#session-chains)'s new link), else nil |
| `ctx.fork?` | whether the session is a fork (`ctx.sessions.fork`): it has a parent but isn't a delegate child, and started from a conversation, so its first prompt isn't its first user message |
| `ctx.model` | the model the session runs on now: its resolved ref (`host:id`), right after `/model` too. A served model is its saved ref (`main:served`), not the id it resolves to (that id is in the turn's records: `/stats`' segments, `model_ref`), so a plugin comparing it against config keeps working |
| `ctx.model_key` | that model's memory overlay key (`<name>.<key>.md`, what `memory_write current_model_only` writes) |
| `ctx.model_names` | the names chi's own per-model config looks that model up under (a `models:` map in config.yml): as typed (an alias), the alias's target, the resolved ref, without the host, the bare id; deduped, most specific first, frozen (`[]` when it doesn't resolve). Match a map of yours over them downcased, first hit, as chi does. Needs chi 0.132.0 |
| `ctx.cost` | the session's spend so far, read now, as a frozen value: `total` (USD, reported + estimated, side requests included; 0.0 before any), `reported` (by providers, `usage.cost`), `estimated` (from `hosts.<name>.models` prices; a generation is one or the other, never both), `side` (recap, `/btw`, `ask_model`: their share of `total`) and `known?` (false while generations or side requests ran but none was reported or priced, so a limit on it can't be enforced; a session with some priced generations reads known, the unpriced ones counting 0). It includes the running turn's finished generations and what earlier workers of the session spent. Use its methods, not its class. Needs chi 0.83.0 |
| `ctx.usage` | the session's work so far, read now, as a frozen value: `turns` (finished ones and the running one), `tool_calls` and `tool_calls_by_tool` (every call, running ones included; canonical names: an alias counts under its tool, a `call_tool` call under the inner tool), `steps` (the loop rounds that dispatched tools, `/stats`' iterations) and `active_ms` (`active_minutes` too): work time, the generations' time plus the finished tool calls' time, never the waits between them (a question, an approval, the user's answer to `ask_user_question`), with `tool_ms_by_tool` its tool part by tool, so a waiting tool's time (`task_wait`) can be left out. Its counts are the ones `/stats` and `chi sessions stats` show, earlier workers' included. Use its methods, not its class. Needs chi 0.100.0 (guard it with `ctx.respond_to?(:usage)`) |
| `ctx.turn_author` | who wrote the running turn when it isn't the session's owner: a participant's `"p:<id>"` (`chi share`); nil for the owner's turns and between turns. Every hook event of such a turn carries the same as `author:`. The handler runs with the owner's power whatever the author ([hooks](hooks.md#participants-turns)): `ctx.secrets` works there, so don't start a sign-in on such a turn. Needs chi 0.105.0 (guard it with `ctx.respond_to?(:turn_author)`) |
| `ctx.turn_interactive?` | whether the running turn was sent from a screen that shows a question and can answer it now: the owner's web tab or TUI (their first prompt, and a Continue tap on such a turn, too), and a thin client's `POST …/ask` (`web:unnamed`), which can answer a question through `…/answer`. False between turns and for every other turn (`chi send`'s, a schedule's, a delegate's, a wake turn, a participant's, a one-shot run), where a `ctx.ask_user` would wait with nobody to answer it: decide without asking there. The peer bundles' dormant send asks only when it is true. Needs the next chi (guard it with `ctx.respond_to?(:turn_interactive?)`) |
| `ctx.tool_id` | inside a tool's block, the run's own id (chi's tool id, `"t41"`), the one a two-arg `refs:` lambda got for its row ([Refs on a tool's row](#refs-on-a-tools-row)); nil anywhere else (a hook, a command, a thread the block started) and for a run with none. Needs chi 0.181.0 (guard it with `ctx.respond_to?(:tool_id)`) |
| `ctx.settings` | the bundle's settings, frozen: config.yml's `bundles: <bundle>:` with the session's own `--set` values laid over it ([Per-session settings](#per-session-settings)); the config alone until the session is bound (in `register` and `chi.ctx`) |
| `ctx.data_dir` | `$XDG_STATE_HOME/samagotchi/plugins/<bundle>/`, created on first use: what the bundle keeps across sessions (its pages read it as `runtime.data_dir`). What belongs to one project goes in a folder `project-<key>` directly inside a folder of it (`<data_dir>/history/project-<key>/`), `<key>` the last part of `ctx.project.memories_dir`: when `chi project init` gives the project a new id, chi moves that folder to it and leaves a link by the old name, and `chi project init --new-id` copies it. A folder `projects/<key>` directly in the data dir moves too; `--new-id` doesn't copy that one. The key must match exactly, and chi follows no link here. Don't name a folder so for another reason. An older chi (0.224.0 and before) moves only the skills bundle's |
| `ctx.session_dir` | this session's own folder there, created on use, read now; nil with no session yet. `ctx.session_dir(create: false)` is the same path with no folder made, for a read, so a session that saved nothing leaves none (a `File.read` of what isn't there raises `Errno::ENOENT`); needs chi newer than 0.143.0. chi removes it when the session is deleted, discarded or pruned, so don't build the path yourself. A `sessions/<id>.json` an older version of your bundle kept moves in as `state.json` (chi still removes one left there). Needs chi newer than 0.142.0 |
| `ctx.session_state_dir` | the folder chi keeps this session's files in, with every other session's. For a path the bundle hands on (vibe-peer names its mail flags beside it); keep the bundle's own files in `ctx.session_dir` |
| `ctx.log` | `ctx.log.info(:event, key: value)`: debug-log records tagged `plugins`, with `bundle=<bundle>` |
| `ctx.messages` | the conversation, as a frozen copy, without the system prompt. While a turn runs, a session worker's (attached, web) adds that turn so far: its prompt, the model's text and the lines merged into it (no tool calls or thinking); a `--non-interactive` one-shot's is the conversation before that turn. Each entry has `role:` (`user`, `model`, `system` or `tool_response`) and `content:`, some a `kind:` (`steer`, `context`…): those three keys are stable, the others stay chi's own. An entry may carry `at`, when it happened (docs/sessions.md, Message times). An entry you or a plugin hid or masked comes as the model reads it, marked `hidden: true` (a dropped step's entries empty, `left_out: true`); an edit made in the running turn shows after it ends. `ctx.messages(through: turn_id)` (experimental) stops at the end of that turn: see [Message actions](#message-actions) |
| `ctx.speaker(message)` | who wrote a message of `ctx.messages` or `ctx.sessions.read`: `:owner`, `:participant`, `:chi` (a note, a reminder, a `!cmd` line), `:sender` (an agent, a parent, `chi send`), `:plugin`, `:model` or `:tool`; nil for a non-Hash. Read it rather than `role:` and `kind:`: it also tells a participant, an agent and a plugin apart. Needs chi 0.196.0 |
| `ctx.redact(text)` | a UTF-8 copy of `text` with what looks like a secret replaced by `[redacted]` and the home folder by `~`, by the rules chi uses for what a participant reads. It knows common key shapes (`sk-…`, `ghp_…`, `AKIA…`, a JWT, a private key block), the value after a name such as `token=`, `api_key:` or `password=`, an `Authorization:` header and a URL's password. **It is a second line of defence, not proof that a text is safe to publish:** a password in a plain sentence, a key of a shape it doesn't know, names and other private text stay, and now and then it takes out something harmless. Redact the whole text **before you cut it**: half a key has no shape. Bytes that aren't valid text are dropped first. Anything but a String raises `ArgumentError`, and an error is raised, never answered with the text as it was: don't rescue it and use the original. The rules can grow in a later chi; a text you stored keeps the redaction it got. Needs chi newer than 0.226.0 |
| `ctx.last_answer` | the newest answer's text as the user saw it: the newest answer bubble of `ctx.messages`, its thoughts (one cut off before it closed too) and tool-call markup taken out, the rule chi's continue note uses. nil when there is none or it was a thought alone; mid-turn, a worker's can be the running turn's interim text. Needs chi newer than 0.153.0 |
| `ctx.found(entries)` | report files (`{kind: "file", path: PATH}`), memories (`{kind: "memory", name: NAME}`) or URLs (`{kind: "url", url: URL}`) listed by the tool's result, so a later working-set touch can say it was found by this tool. Call it during the tool handler; guard optional use with `ctx.respond_to?(:found)`. |
| `ctx.messages_partial?` | whether `ctx.messages` leaves out a running turn (a `--non-interactive` one-shot mid-turn), so a plugin can say what its answer is about |
| `ctx.conversation` | what the model is sent, to read and change: `entries(kind:)`, `edit(ops, note:, dry_run:)`, `restore(batch)`. From a hook on the turn or a command between turns, never a thread of the plugin's own: see [Editing what the model is sent](#editing-what-the-model-is-sent-ctxconversation). Needs the next chi (`ctx.respond_to?(:conversation)`) |
| `ctx.prompt_files` | the files whose text is in the session's system prompt now: the AGENTS.md chain (the work tree top down to the cwd) and the appended files (`append_system_prompt:`, `--append-system-prompt`); absolute paths, in prompt order, `[]` before the first build |
| `ctx.objectives` | the session's [objectives](internals/objectives.md), read now, as a frozen value: `empty?`, `items` (each `id`, `text`, `status` `"active"`, `"done"` or `"dropped"`, `done_when`), `find(id)`, `text` (the lines the model is shown) and `moves` (the latest move per id; mid-turn, a worker's leaves the running turn's out). An edit not yet absorbed counts. Empty when the session has none. Use its methods, not its class. Needs chi newer than 0.148.0 |
| `ctx.notify(text, level: :info, fallback_for: nil)` | one line to the user, labelled by the bundle (`my-bundle> …`). Every UI shows it, during a turn (a tool, a hook) or between turns (a command). `fallback_for: :display` marks a line that repeats the answer's display (`event[:present]`), which a UI that renders the display leaves out (`fallback_for: :editor`: a file the viewer could open from a ref in its editor): see [Hooks](hooks.md#what-a-hook-can-do-the-runtime). The keyword needs chi 0.35.0 (it raises on an older chi) |
| `ctx.card(title:, body: "", actions: [], level: :info, id: nil, between_turns: false)` | a card in every UI, returning its id: see [Cards](#cards) (`between_turns:`: never a running turn's) |
| `ctx.ask_user(question:, options:, header: nil, allow_freeform: false, effects: nil)` | a single-select question through the question flow: `{selected:, freeform:, selected_indices:}`, or nil (no one to ask, cancelled, bad options or effects). One question is open at a time: asked while another is (an approval, say), it waits and shows once that one closes. `effects:` tags the options a parent agent's answer is held to (label => `:spend`, `:permit`, `:permit_wide` or `:deny`; untagged = `:answer`): tag every option that spends or permits, and never let text alone or a dismissal do either ([hooks.md](hooks.md#what-a-hook-can-do-the-runtime)). It needs a chi newer than 0.85.0 |
| `ctx.cancelled?` | whether the running turn was cancelled (a long tool should stop) |
| `ctx.cancel_controller` | the `Samagotchi::CancellationController` `ctx.cancelled?` reads **on this thread**: inside an init task the task's own, else the running turn's; nil when neither. Read it on the thread that does the work, then hand it on: as `ctx.http`'s `cancel:` (it is the turn's inside a service's start block too, where `ctx.http`'s default is none) or to a thread of yours that polls it. A thread of yours that calls `ctx.cancelled?` itself gets its own thread's answer (the turn's), never the init task's. Experimental until 1.0; needs chi 0.183.0 or newer (`ctx.respond_to?(:cancel_controller)`) |
| `ctx.turn_running?` | whether a turn runs now. An `:after_turn` hook runs inside its turn, so a card a thread shows before the turn is over belongs to that turn's block, which the web collapses: wait for this to go false. Needs chi newer than 0.148.0 |
| `ctx.steer(text)` | put text into the running turn: its own user message at the loop's next boundary, shown as `my-bundle> nudged: …`. The model reads it with a header naming your bundle (`[Steer from the my-bundle plugin, mid-task. …]`); the session keeps the raw text. Returns true when queued, false with no turn running (it never starts one; that is `ctx.sessions`' send). Dropped (logged) if the model answers or the turn ends first. Safe from any thread: an anytime command, a hook (false from `:after_turn`), your own |
| `ctx.stop_turn(reason)` | stop the running turn after a warn notice with the reason; true when it stopped one now. In a `:before_tool_call` block it also denies that call |
| `ctx.stop_generation(reason)` | cut the generation that is streaming: the turn goes on and the model is asked again ([hooks.md](hooks.md#watching-the-stream)). Shows nothing: post your own notice. True when it cut one now |
| `ctx.ask_model(messages:, prompt:, …)` | a side answer from the session's model: see [Side answers](#side-answers-ctxask_model) |
| `ctx.judge(name, state:)`, `ctx.judge_later(name, state:) { |result| … }`, `ctx.judgments` | a cheap System 1 question this bundle declared, saved as a run: see [Judgments](#judgments-chijudgment-and-ctxjudge) |
| `ctx.sign_in(title:, button:, timeout: 300, port: nil, path: "/callback", cancel: nil) { \|redirect_uri\| address }` | send the owner to an address and get back where the browser was sent: see [Sign-in](#sign-in-ctxsign_in) |
| `ctx.secrets` | the bundle's tokens, kept apart from its data files (`get`, `set`, `delete`, `update`): see [Secrets](#secrets-ctxsecrets) |
| `ctx.chips` | the bundle's own chips in chi web's session bar (`set`, `remove`, `list`): see [Chips](#chips-ctxchips) |
| `ctx.reply(title:, body:, warn:, rows:, actions:, secret:)` | a private command's answer as a reply (rows, buttons, forms, a value shown once), returned from its block: see [A reply](#a-reply-ctxreply) |
| `ctx.panels` | a view panel's chip words, dot and look while the session runs, and `refresh` (an open panel asks again): see [A view panel's chip](#a-view-panels-chip-ctxpanels) |
| `ctx.grants` | core's grants for the session: its participants, invite, cap and revoke (`list`, `usage`, `terms`, `invite`, `set_cap`, `revoke`): see [Grants](#grants-ctxgrants) |
| `ctx.http` | an HTTP client for calling services (`get`, `post_json`, `request`, `stream`): see [Calling services](#calling-services-ctxhttp) |
| `ctx.sessions` | fork, send to, read, list and stop other sessions, and name the schedules a stop leaves waiting: see [Other sessions](#other-sessions-ctxsessions) |
| `ctx.toolkit` | the name of the session's toolkit (`full` for a session from before toolkits); nil with no session |
| `ctx.declared_tools` | the tool names the session's next turn declares (its toolkit resolved, with its own adds and removes): ask this, not the name, whether a tool is there. Your bundle's own `chi.tool` tools are in it only on a kit that declares them (`full`, an `add:`); elsewhere they are reachable, not declared (the testing kit answers every tool, as on full, unless `bundle.set(declared_tools: […])`) |
| `ctx.use_toolkit(name)` | put the session on toolkit `name` (yours from `chi.toolkit`, or chi's): saved, applied at the next turn's start and announced (`toolkit> toolkit: NAME from the next turn's start`, the web's tools chip follows). Only before the session's first model reply and outside a turn (the declared tools start every request, and a plugin doesn't ask first); otherwise it returns false and changes nothing: tell the user to run `/toolkit NAME`. An unknown name raises ArgumentError. Needs chi 0.66.0 |
| `ctx.load_tools(names)` | load tools the session reaches but doesn't declare, so the model calls them by name: built-ins and plugin tools (`"delegate"`, `"chi/delegate"`, `"chi/claude_send"`), MCP tools (`"mcp_fs_read"`, `"fs/read"`). Returns the names it staged (the wire names); a declared tool, one loaded before, a removed or unknown one is skipped (an unknown one logged), so calling it every turn is fine. From a `before_turn` hook it loads for that turn; anywhere else (mid-turn too) from the next turn's start. Call it from a hook: before the session's first turn its toolkit isn't applied yet and nothing resolves. **A hint, not access**: the tools keep their guardrails and approvals, and only a host that takes tool changes (`api: anthropic`, not Fireworks) gets one, as a system message after the user's (`[tools loaded: delegate (your-bundle)]` in the session, a notice line live); elsewhere nothing is sent or saved, and the tools stay reachable with `call_tool`. A hook may switch the model after you call it, so the return value can't promise delivery. Raises ArgumentError for anything but an Array. Needs chi 0.99.0 |
| `ctx.context` | attach outside text to this session and list it: see [Attached context](#attached-context-ctxcontext) |
| `ctx.cache_confirm(line, changed:)` | inside a command: nil to apply a prompt-cache-restarting change now, or a confirm to return as `[text, confirm]`: see [Commands that ask](#commands-that-ask-ctxcache_confirm). Needs chi 0.132.0 |

The Engine itself is never handed to a plugin.

### What am I saving, and who owns it?

`ctx.data_dir` is one folder for every session on the machine, so what a bundle keeps there needs a key that says whose
it is. People and agents work in several git worktrees of one project: with the folder as the key, each worktree learns
everything again. Pick the key by the owner:

| What you save | Its owner | The key |
|---|---|---|
| what follows from a setting (a server's tool list) | the setting | a digest of the setting; the folder counts only when the setting names one |
| what is true of the project (which command is slow, notes, an index) | the project | `ctx.project.root`, or a folder `project-<key>` (the `ctx.data_dir` row above) |
| what is true of these files now (a build's output, a changed file) | the checkout | `ctx.repo_root` |
| what belongs to one conversation | the session | `ctx.session_dir`: no key needed |
| what the user allowed (a permission, a trusted folder) | exactly what they said yes to | never a wider one: a yes in one worktree is not a yes in another |

- **A path inside a saved key or text is relative to the checkout** (`ctx.repo_root`): `/work/app-fix-a/web` is `web`, the
  same in every worktree.
- `ctx.project.root` names the project; don't run or read there. It is the main checkout, often on another branch, and a
  git folder for a bare repository. It is nil outside a project: fall back to `ctx.cwd`.
- Test it with the kit's `sandbox.worktrees`: learn in `one`, ask in `two` (known) and in `plain` (not known).

### Editing what the model is sent: `ctx.conversation`

`ctx.messages` is a copy to read. `ctx.conversation` changes what the model is sent from the conversation, the way
`/edits` and the page's "Don't send … to the model" do ([llm-context-edits](internals/llm-context-edits.md)): the
session keeps every original, the user sees each edit (a ✂ row, `/edits`, the page's list) and can take it back.

```ruby
rows = ctx.conversation.entries(kind: :tool_result)   # also :step, :answer, :message; no kind: all
rows.first  # => ref "t41", kind :tool_result, turn 3, tokens 2100, tail_tokens 9400,
            #    state "sent" (or "dropped by loop-guard (b3f9)", "edited by tidy", "forgotten"…),
            #    text (what the model reads), tool "execute"
plan = ctx.conversation.edit([{ op: :drop, refs: ["t41", "step:t44"] }], note: "big outputs", dry_run: true)
plan.freed_tokens; plan.tail_tokens; plan.cost   # what it would free, what the server reads again, in words
done = ctx.conversation.edit([{ op: :replace, ref: "#57:3fa2", text: "my key is [redacted]" }], note: "redact: API key")
done.batch    # => "b7k2": restore(done.batch) takes the edit back
done.refused  # => [{ ref:, why: }]: refs chi kept as they were, with why
```

- **Ops.** `drop` leaves entries out: a tool result (`t41`), a whole step (`step:t41`: the model's calls and their
  results), an answer or a message. `replace` sends `text` in place of one entry, after a line naming your bundle and
  the note (`(edited by tidy: redact: API key)`); it needs a note. A dropped tool result keeps its call, with a
  short stub for its output, so the step still reads whole; a dropped step is left out. `restore(batch)` (or a
  ref, or a list) takes back your bundle's own edits only; `forget` is the agent's.
- **Text.** `text` is what the model reads: a hidden or masked entry gives its masked form, never the original.
- **Asks.** A plugin's edit is the user's to see, so some ask first, as a card (rule `llm-context-edit`): a change to
  a message that is not the model's (the user's, a participant's, a note). So does a batch that would stop sending
  more than half of what the model would be sent now without them (`llm-context-wipe`: all plugins' edits of the turn
  count, the agent's own forgets don't). A Deny raises nothing: the call returns with every ref in `refused`. Where
  nobody can be asked (a delegate's session, a one-turn run) such an edit is refused. A dry run never asks.
- **Others' edits.** An entry another hand dropped or replaced (the user, the model, another bundle) is theirs:
  your edit of it is refused (`dropped by the user`, `edited by tidy`).
- **Where it runs.** From a hook on the running turn (`before_generation`, `after_tool_call` and later), an edit
  goes on the turn's own copy: the next request sends it. In `after_tool_call` the running call's own result
  isn't in it yet: edit it from the next `before_generation` (the event's `tool_id` names it). From `after_turn`
  or a command between turns it goes on the stored conversation (the next turn sends it). These raise
  `Samagotchi::Plugin::ConversationError`, and nothing changes: a thread of the plugin's own (a service, a
  `Thread.new`), a command beside a running turn, a `before_turn` hook (the turn's conversation starts with its
  first request) and any call in a participant's turn. An edit between turns that waited (a card) while the
  conversation changed (a turn ran) saves nothing and raises too: "the conversation changed while this ran:
  nothing was saved; run it again".
- **Cost.** The model's provider reads what follows an edit again (a prompt-cache miss): `cost` says how much.
  Edit what is big and will not be needed; a dry run first tells you whether it is worth it. Dropping useful steps
  confuses a model: drop what failed or repeated.

A whole sample, a key masked in the user's message (asked) and big outputs dropped between turns, is
`spec/fixtures/conversation_tidy_bundle/plugin.rb`; loop-guard's `drop_repeats`
([bundles.md](bundles.md#the-loop-guard-bundle)) is the shipped user.

### Per-session settings

A bundle's settings are config.yml's, for every session. A setting a session may have of its own (a child's cap,
say) is one the manifest lists in `session_settings:`; `chi --set BUNDLE.KEY=VALUE` and `chi send --new --set …`
(which also take a few core keys, `--set recap.enabled=false`: see
[Per-session settings](configuration.md#per-session-settings)) then give it to a new session, saved with it (a respawn, a fork and a continued link keep it; a delegate child
doesn't). chi refuses a bundle that isn't installed (or that needs a newer chi, or whose plugin doesn't load) and a key the manifest doesn't
list, so a typo isn't saved. A manifest that types a key (`session_settings: {cap: number}`: `number`, which
takes off too, `boolean`, `string`, or `any`) gets only a value of that type: `--set my-bundle.cap=five` is refused,
exit 2, as a key it doesn't list is (a mapping needs a chi newer than 0.91.0). Values are typed simply: an integer (`3`, `-1`) or a decimal (`2.5`, `.5`, `1e1`)
is a number, `true`, `yes` and `on` are true, `false`, `no` and `off` are false (any case, as config.yml's YAML reads
them), and anything else stays the text as given (`010`, `0x10`, `3:30`, `y`, `null`; YAML would read the first
three as numbers and `null` as nothing); a key typed `string` keeps its text as given (`yes`, `5`, `1.10`); `POST /api/sessions` `settings` (`{"my-bundle.cap": 3}`) types its strings the same way and
keeps JSON numbers and booleans. A name that is a core session setting is always chi's: a manifest whose
`session_settings:` key `K` makes `NAME.K` one (a bundle `recap` offering `enabled`) is refused at install, and
`chi bundle check` reports it as an `error clash`, in the same words. `ctx.settings` is the config's section with the session's values laid over it (one level: a session's
`cap` replaces the config's `cap`). Read such a key from `ctx.settings` where it is used, not in
`initialize(settings)`: that runs once at load, before any session, and gets the config only.

## Cards

A card is a small framed message with buttons: a title, a body and
actions. Core draws it in both UIs (the attached TUI and the web); a plugin has no JS or CSS of its
own.

```ruby
id = ctx.card(title: "Build finished", body: "**3** warnings in `lib/`",
              actions: [{ label: "Show them", command: "/warnings" }],
              level: :warn)
ctx.card(id: id, title: "Build finished", body: "no warnings left")  # replaces it
```

- `title:` is required. `body:` is markdown in the web. The terminal shows
  it wrapped, with the markdown cheaply stripped: `**bold**` and `__x__`
  lose their marks, backticks and code fences go, headings lose their `#`s,
  and lists stay as they are.
- `actions:` are up to 6 `{label:, command:}`. A command is a line the
  session runs as if the user typed it: `/hello again`, `/model x`, a
  plugin's own command. The web shows a button; the terminal shows
  `→ /hello again`, to type. A button's command leaves no echo: the web
  sends it with `card: true` (`POST /api/sessions/:id/command`), its
  `command_queued` and `command_ran` carry `card: true`, and no UI shows
  its line; the web shows a bubble only when the command answers with
  text or fails.
- An action can open an address instead: `{label:, url:}` (exactly one of
  `command:` / `url:`; both or neither raise). The `url` is an absolute
  `http(s)` address with a host and no userinfo (`https://linear.app@evil.example`
  is refused), at most 4096 characters, and `label:` is required. The web
  draws a link that opens it in a new tab, its host as the tooltip, with a
  muted line under the buttons naming each host the card's links open
  (`opens linear.app`), so a label can't hide where it leads; the terminal
  prints `→ <label>`, then the address whole on its own line (no frame, not
  wrapped) for a click or a copy. Opening it sends nothing to the session,
  and a url action doesn't make a card ask: a running turn's card with only
  url actions doesn't hold the turn's stage or the "needs you" badge. It
  needs chi 0.183.0: set `requires_chi: ">= 0.183.0"` in the bundle by hand
  (`chi bundle check` can't see an action's keys); an older chi refuses the
  card with `ArgumentError`.
- `rows:` (optional) is a list to pick from, up to 8 `{title:, sub:}` (one line each, control characters taken out): the web draws each row with
  its title, its sub line under it and its own buttons, the actions whose `row:` is its index (0-based), up to 3 a
  row and apart from the card's 6; the terminal prints each row, its `→` lines indented under it. An action with
  `primary: true` is drawn solid in the web (the others are ghost buttons). claude-peer's "Claude Code sessions
  here" is one: a row per Claude, Show and Pair on each. A card with rows is never a notice.

  ```ruby
  ctx.card(title: "Claude Code sessions here", rows: [{ title: "coordinator", sub: "~/p/s · started 3 h ago" }],
           actions: [{ label: "Show", command: "/claude show 1a2b3c4d", row: 0 },
                     { label: "Pair", command: "/claude pair 1a2b3c4d", row: 0 }])
  ```
- `level:` is `:info` or `:warn` (the warning colour).
- An `:info` card with no actions and a body of one short line (up to 160
  characters) is a notice: the web shows it as a one-line row,
  `▸ check-in: Nudged the model at 105 tool calls.`, that opens on a click,
  like a resolved question. A warn card, one with actions and one with more
  to read stay framed cards.
- `id:` names an earlier card to replace. Without one a new id is made. The
  web updates the card in place; the terminal prints it again, marked
  `(updated)`. A card that waits for something (a model's answer) shows
  first, then is replaced.
- A bad card (no title, a bad level, action or row) raises `ArgumentError`.

Where it shows:

| | during a turn (a tool, a hook) | between turns (a command) |
|---|---|---|
| attached TUI | where it happens | as it arrives |
| web | a row of the running step | between the turns |

In the web, a turn's block collapses when the turn ends. A `:warn` card, and
any card of a turn that ended without completing (cancelled, failed, the
worker gone), then moves out of the block, after the turn's end line, so it
stays in sight; a reload puts it in the same place. An `:info` card of a
completed turn stays in its step. A card that asks (check-in's) sits beside the block, in the order it showed live:
where it stopped asking, or after the turn's answered questions when it still asked at the end; a reload puts it
there too.

Between turns, a card goes above the first turn prompt after it, live and
after a reload. A failed turn whose prompt went back to its sender isn't a
turn: its prompt line comes after the cards shown before it, and before those
shown after. After a reload a card a command showed names it (`from /short`),
its line being gone.

An [anytime command](#anytime-true)'s cards show as it shows them, after its
line, in every UI, whether a turn runs or not.

A card from a thread of your own (a sign-in's result, a server's state) that a turn happens to be running beside
lands in that turn's block, which the web collapses when the turn ends. `between_turns: true` keeps it out: while a
turn runs it is shown as an anytime command's card is (outside the turn's block, marked `anytime: true`), else as
any card between turns. It is the rule chi's own sign-in cards follow. The test kit records it on the card
(`between_turns: true`). The keyword needs chi 0.183.0 or newer (an older one raises `ArgumentError`).

A worker keeps its last 20 cards (questions included) and, apart, its
last 20 hook notices, for a UI that joins later; a question still waiting
for its answer is always kept. The web shows them where they arrived after a reload (a turn's
notice as a row of its step, above the call it came before); the attached
TUI shows the cards and between-turns notices since the last turn when it
joins. The worker saves them in the session's folder (`cards.json`, the same
caps), so they outlive it: the web shows them in place for a stopped
session, and the next worker (an idle exit, a restart, `chi sessions stop`
then a new turn) starts from them. Load warnings and a question still
waiting when the worker went are not saved.

The event is `{type: :card, id:, source:, title:, body:, level:, actions:,
in_turn:}` (`source` is the bundle; each action `{label:, command:}` or
`{label:, url:}`), plus `command:` when a session command
showed it (`"/short"`), logged as `card` with its source, id and title.

## Chips: `ctx.chips`

A bundle can draw a chip of its own in chi web's session bar, after the peer chips and the attached sources: a short
label for something that holds for the whole session (cost-cap's `cap · $4.10 of $5.00`). A tap opens a small card
with the bundle's text and up to four buttons, in a card's shape. The chips are stored with the session, so chi web
shows them when no worker runs, and they stay until the bundle removes them.

```ruby
ctx.chips.set("cap", label: "cap · $4.10 of $5.00", state: :warn,
              title: "cost-cap: 82% of this session's cap",
              body: "This session has used **$4.10** of its **$5.00** cap.",
              actions: [{ label: "Raise to $10", command: "/cap 10", primary: true },
                        { label: "Turn the cap off", command: "/cap off" }])
ctx.chips.remove("cap")   # => true when there was one
ctx.chips.list            # => this bundle's chips by name: {label:, state:, dot:, title:, at:, body:, actions:, set_at:}
```

- The name follows a source name's rules (lowercase letters, digits and `-`, at most 40). A chip is its bundle's: a
  bundle sees and changes only its own, at most 3 (a 4th `set` raises `ArgumentError`).
- `label:` is required: one line, cut at 40 characters. `state:` is `:ok` (the default), `:warn` or `:error`, core's
  three looks: a bundle brings no colours or styles of its own. `dot: true` adds a dot. `title:` is the tooltip.
  `at:` (a Time or an ISO 8601 string) draws an age after the label (`· 3m`) that ticks every minute, so a chip that
  stops being updated shows how old it is.
- `body:` is markdown, as a card's. `actions:` are a card's actions (a `command:` or an http(s) `url:`, `primary:`
  drawn solid), at most 4. A command runs as a card's button runs it: its reply shows in the conversation, the line
  isn't echoed as typed, and it never asks for the cache. A url opens in a new tab, its host named under the buttons.
  A chip with no body and no actions opens nothing: it is a label only.
- `set` returns whether it changed anything. The same chip again writes nothing and tells no one, so a hook may call
  it each time (cost-cap sets its chip after every generation, never per streamed token). A change is one small file
  write, one event to the open tabs and one read of the strip from each.
- With no session yet (`chi.ctx` at load, an init task before the first session) `set` and `remove` do nothing and
  return false, `list` is `{}`.
- The chips live in the session's folder (`chips.json`) and don't make a session count as used: a bundle that sets
  one at session start leaves an untouched session discardable. A continue or a fork copies none (set them again
  there); deleting the session removes them. A bundle that is uninstalled (or one this chi refuses) has its chips
  left out of the strip.
- chi web only: the terminal draws no chips. A `--non-interactive` one-shot sets them too, shown when the session is
  opened in chi web later. A participant never sees them.
- It needs chi 0.196.0: set `requires_chi: ">= 0.196.0"` ([releasing](releasing.md)); an older chi refuses the
  bundle rather than call a `ctx.chips` it doesn't have. In the test kit chips are in memory: `bundle.chips` (this bundle's, by name, as
  stored) and `bundle.chip_writes` (how many changes were written).

## Grants: `ctx.grants`

Core's grants for the command's session, as the participants bundle's `/share` and `/participants` use them: the
same store, checks and words as `chi share` and chi web's routes (`ParticipantGrants`). Grants, tokens, the gate,
roles and link codes stay core's; a bundle only asks. Needs a chi newer than 0.205.0 (guard it with
`ctx.respond_to?(:grants)`).

```ruby
people = ctx.grants.list      # => [Participant]: id, name, state (:active, :revoked, :expired, :outdated), active?,
                              #    cap (dollars), expires_at, last_used_at (Times, nil for none), revoked_by, identity
ctx.grants.usage              # => { "p_ab12cd34" => { turns: 2, cost: 0.75 } } (zeros for one with none)
ctx.grants.terms              # => Terms: warning (what their turns do, or why no one can be invited now), identity_header
invite = ctx.grants.invite(name: "Alex", expires: "3d", cap: 2, identity: nil)
invite.link                   # shown once: put it in the reply's secret:, never in a card, a notice or a log
invite.local_only?            # true when it opens on this machine only (no public URL, no LAN address)
ctx.grants.set_cap("p_ab12cd34", 5)   # => the Participant
ctx.grants.revoke("p_ab12cd34")       # => the ones it revoked (no id: every participant of the session)
```

- `list` is one small file read: cheap enough for a chip. `usage` reads the session's whole analytics file and
  `terms` loads the session (and reads its worker's link file): call them for a panel's view, not on every event.
- `expires` is `Nh` or `Nd`, 1h to 30d (nil: the config's `web.participants.expires`); `cap` is dollars, 0 to 1000
  (nil: `web.participants.cap`); `identity` binds the link to that email, only where `terms.identity_header` is set.
- Every refusal is a `Samagotchi::Plugin::CommandError` in the store's words, with the argument at fault as its
  `field` (`name`, `expires`, `cap`, `identity`, `who` for an id): a command lets it go, and its answer is the error
  (`/share: cap: a cap is $0 to $1000`). An invite without the participants bundle, or on a worker that can't serve
  participants, is refused the same way, and so is a call with no session.
- The link is built from the asker's chi web: for a private command chi web relayed, its public URL (a one-time code
  link) or the address the asker reached it at; for a terminal's ask, this machine's (the config's or a running
  tunnel's public URL, else the local chi web). `inspect` never shows a link or a token.
- **`invite`, `set_cap` and `revoke` run only in a private command's handler** (`chi.command … private: true`),
  whose answer only the asker gets. Anywhere else (a tool, a hook, a public command) each raises `CommandError`
  ("ctx.grants.invite runs only in a private command (chi.command … private: true)") first thing, before any value
  is checked, and writes nothing. `list`, `usage` and `terms` work everywhere. Why: a tool's result is saved in the
  session and sent to the model, and the model's answer, which every participant reads, can repeat the link (so can
  one made in the owner's own turn); a tool that sets a cap would let a participant ask the model for a bigger one.
  `list` gives each one's bound email (`identity`): keep it out of a tool's result too.
- In the test kit `ctx.grants` works on a double in memory, with the same checks: `bundle.message_actions                                   # the manifest's buttons on an answer (Message actions, above)
bundle.recorder.grants.add(name:
  "Alex", last_used_at: Time.now - 30)` seeds a participant, `.terms =` and `.usage =` set what those answer, `.calls`
  records invite, cap and revoke, and an invite's link is `Samagotchi::Testing::GrantsDouble::LINK`.

## Side answers: `ctx.ask_model`

```ruby
answer = ctx.ask_model(messages: ctx.messages, prompt: "what did we decide about the cache?",
                       system: "Answer briefly.", timeout: 120, max_tokens: 400)
```

One request to the session's current model on its host, resolved as a turn
resolves them (a `/model` switch counts). It has **no tools**, thinking is
off, and it writes nothing: the conversation, the saved session and the
next turn never see it, and no hook fires. It returns the answer text.

- `messages:` go as a transcript, filtered like the idle recap's: no system
  prompt, tool calls, tool output or thinking, and an image is a line
  naming it (`[image shot.png]`). A long one keeps its tail (32,000
  characters). The transcript and `prompt:` go in one user message.
- `system:` has a short default ("answer about the conversation below,
  briefly, and don't continue its task").
- `max_tokens:` defaults to 1024. An answer cut off by it ends with `…`.
- `cancel:` takes a `Samagotchi::CancellationController`; cancelling it
  aborts the request.
- `model:` names a configured model instead of the session's: `"host:id"` for a host in config.yml `hosts:`, an
  alias from `models:`, or a bare id one of the hosts lists or declares. The host's own key and settings are used;
  a plugin never names a URL or a key here (that is [`ctx.http`](#calling-services-ctxhttp)). A ref that names
  nothing configured raises `ArgumentError`, asking nothing: a typo never goes to another model.
- It blocks until the answer comes, so call it from an anytime command or a
  thread of your own. A local server that runs one request at a time
  (llama.cpp with one slot) answers it after a running turn's current
  request.
- It raises `Samagotchi::Plugin::ModelError` when the request fails or
  times out (the message says why), and `Samagotchi::Plugin::ModelCancelled`
  when cancelled.

It goes through the host's OpenAI API (`/v1/chat/completions`), which
llama.cpp serves on a native host too.

Each call counts in the session's side requests, under the bundle's name: `/stats`' `side requests:` line and the
web's ctx tooltip (`2 (btw 1, recap 1) · …`), with its tokens and its cost (reported, else estimated from the target
model's price), never in the session's own totals.

## Judgments: `chi.judgment` and `ctx.judge`

A judgment is a small question for [System 1](system-one.md), the cheap judgment model: a yes/no with a probability, a
choice, or a score, in about the time a tool call takes. Where `ctx.ask_model` gets free text from the session's model,
a judgment gets a number from the model the user set for this, and every ask is saved, so a later comparison or
fine-tune has what was sent and what came of it. It is chi's own layer (approvals use the same `Client` and runs) and
gives a bundle no new power. Needs chi 0.142.0 (guard it with `chi.respond_to?(:judgment)`).

```ruby
def register(chi)
  chi.judgment "progress", questions: { "progress" => { type: "noul", instructions: "Is this turn still making progress?" } },
                           positive: "keep_going", negative: "stop"

  chi.on(:after_tool_call) do |_event, ctx|
    @run = ctx.judge_later("progress", state: { prompt: @prompt, calls: @calls }) do |result|
      next if result.no_judgment? || result.audit?

      ctx.notify("this turn looks stuck") if result.p < 0.2
    end
  end

  chi.command("/going", "Say the turn is fine") do |_args, ctx|
    ctx.judgments.label(@run, "keep_going", by: "command")
    nil
  end
end
```

**It is off until the user says so.** The full name is `<bundle>.<name>` (`check-in.progress`), and it asks nothing until
config.yml's [`system_one.judgments`](configuration.md#bundles-judgments) gives it a mode, `audit` or `on`, which it can
also give a host and a model of its own. Neither `audit` nor `on` changes anything by itself: `result.audit?` is the bundle's
to honour (in audit, look and don't act). A full name is dot-separated words of a-z, 0-9, `_` and `-`, so a bundle whose
name has a capital or a dot fails to load on this call. `approvals`, `context`, `guardrails` and `toolkit` as a first word and
`.replay` at the end are core's.

`chi.judgment`:

- `questions:` is a map of id to `{type:, instructions:, criteria:}`: `"noul"`, `"choice"` (criteria: `{name => description or
  nil}`) or `"score"` (criteria: a list of levels). Or a callable given `ctx`, called at each ask, where they vary per
  session. A plain map is checked when declared, a bad one failing the plugin's load; a callable's result at each ask, raising there.
- `positive:` and `negative:` name the label values that say the answer was right and wrong (a word or a list). They
  are saved in each run for a later comparison, and don't limit `label`.

`ctx.judge(name, state:)` asks and waits, at most `system_one.timeout_ms`. `name` is as declared, without the bundle.
`state:` is a String, Hash or Array: what the question is about, sent to the System 1 host and saved as sent (bytes that
aren't UTF-8 replaced). It stops when the turn is stopped, as `ctx.http` does. **It returns a Result, and doesn't raise for
anything that goes wrong on the way:**

| On the Result | |
|---|---|
| `no_judgment?` | no answers |
| `answers` | `{id => answer}`: `.noul`, `.choice`, `.score` (a score is the probability-weighted level index, not a level number), `.level` (the name of the most likely level, when the response has a legend), `.confidence`, `.probabilities` |
| `p(id)` | a `noul` question's probability of yes (nil for no answer, or another type); no id: the only question's |
| `audit?`, `mode` | the judgment's mode: `"off"`, `"audit"` or `"on"` |
| `run_id` | for `ctx.judgments`; nil when no run was saved |
| `reason` | why there's no answer, below; nil with answers |

| `reason` | When | A run? |
|---|---|---|
| `:off` | no mode set | no |
| `:no_host` | no `system_one.host`, nor one of its own, or a config still on the moved `guardrails.system_one` keys | no |
| `:no_session` | no session bound yet | no |
| `:failed` | the host couldn't be reached, timed out, refused, or sent something unusable | yes, with `failure` |
| `:cancelled` | the turn was stopped during the ask | yes, with `failure: "cancelled"` |
| `:busy` | `judge_later` only: this judgment's last one still runs | yes, `asked: false` |

An undeclared name or a bad `state:` (not a String, Hash or Array, or nested too deep) raises `ArgumentError`, as `ask_model` does for a bad model, and so does `ctx.judge` in a
`:generation_progress` handler, whose stream it would hold.

`ctx.judge_later(name, state:) { |result| … }` asks on its own thread and **returns the run's id at once** (nil when no run will be
saved). One per judgment runs at a time. The block is optional, and gets the Result once, on another thread, however
the ask went, also when nothing was asked. A block that raises is logged.

Reloading the bundle swaps its judgments. An ask already in flight finishes with its old questions and block;
the next ask uses the new declaration.

- **The block's `ctx.*` act on the session as it is then**, not as the handler's event: the turn may have ended, or the
  worker moved to another session. Compare `ctx.session_id` with the one you started from before acting.
- A `judge_later` still running when chi shuts down gets a second, then it and its run are lost. On `chi -p
  --non-interactive` this is the usual end of a slow ask.
- Snapshot what you need: the block sees only what it closes over.

`ctx.judgments.label(run_id, value, by: nil, strength: nil, question: nil)` saves what came of a run, as a later line on it;
`ctx.judgments.acted(run_id, what)` saves what the bundle did about it. Both return whether they saved anything. `value`
and `what` are the bundle's own words (up to 200 characters), mapped only at analysis. `by:` says what said it, always after
the bundle's name (`check-in:card`). `strength:` is `"strong"` (the user said so) or `"weak"` (they may have clicked out of habit).
A `nil` id saves nothing and isn't an error, so a run that wasn't saved needs no check; an id of anything this bundle didn't declare raises `ArgumentError`.

**What's saved.** A run holds the state as sent: prompts, commands and whatever else the bundle put there, in the
user's state dir, for as long as sessions last ([System 1's saved runs](system-one.md)). Nothing is saved for a scratch
session or in a participant's turn, later lines included (those asks still go to the host). `system_one.runs: off` stops all of it.

**Cost.** A judgment stays out of the session's spend, as all of System 1's do, and **a bundle's judgments on a hosted host aren't under a
cost cap**. At about $0.000015 a question that's accepted; ask at a human pace all the same, not per stream batch. The tokens a host reports are
saved in the run (`usage`).

## Calling services: `ctx.http`

```ruby
# The http-echo bundle (spec fixture, docs/plugins.md "Calling services"):
# one tool that asks a local HTTP service and returns its answer.
class Plugin
  def initialize(settings)
    @url = settings.fetch("url", "http://127.0.0.1:9000/ask")
  end

  def register(chi)
    chi.tool "ask_service", "Ask the local question service and return its answer",
             params: { question: { type: "string", description: "What to ask", required: true } },
             label: "asking" do |args, ctx|
      res = ctx.http.post_json(@url, { question: args["question"] }, timeout: 5)
      if res.ok?
        res.json["answer"].to_s
      else
        ctx.log.warn(:ask_failed, status: res.status)
        "the service answered #{res.status}"
      end
    rescue Samagotchi::Plugin::HttpError => e
      "the service is not reachable: #{e.message}"
    end
  end
end
```

That is `spec/fixtures/http_echo_bundle` (a spec keeps the two the same; `chi bundle install` it to try it): the
shape to copy for a plugin that calls a service, tested on `bundle.http` as in
`spec/samagotchi/plugin/http_echo_bundle_spec.rb`.

One way to call an HTTP service, with timeouts, errors, logging and Stop handled the same for every bundle.
`Net::HTTP` stays available for what this doesn't do (multipart, redirects, connection reuse).

| | |
|---|---|
| `ctx.http.get(url, headers: {}, timeout: 10)` | GET |
| `ctx.http.post_json(url, body, headers: {}, timeout: 10)` | POST `body` encoded as JSON, with `Content-Type` and `Accept: application/json` (unless `headers` names them) |
| `ctx.http.request(method, url, body: nil, headers: {}, timeout: 10)` | GET, POST, PUT, PATCH, DELETE or HEAD; `body` is a String sent as is (set your own `Content-Type`) |
| `ctx.http.stream(method, url, body: nil, headers: {}, timeout: 10) { \|res\| … }` | as `request`, the answer streamed to the block (below); returns the block's value |

Every call also takes `cancel:`, a `Samagotchi::CancellationController`, which replaces the default (below).

- `url` is a String or URI, `http` or `https`. A bad URL, another scheme, an unknown method, a bad header, a
  `timeout` that isn't a positive number, or a body `post_json` can't encode as JSON raises **ArgumentError**
  before any request.
- `timeout` (seconds) is the connect, the write and the **per-read** timeout, not a total deadline: a server that dribbles
  bytes can take longer.
- It returns a `Samagotchi::Plugin::Http::Response`: `status` (Integer), `headers` (frozen, lower-case names,
  repeated values joined with `", "`), `body` (a String, `""` for HEAD or no body), `ok?` (2xx) and `json`. A
  **4xx or 5xx is returned, not raised**: check `ok?`. A redirect is not followed: the 3xx comes back with its
  `location` header.
- `body` is tagged UTF-8 when its bytes are valid UTF-8, else left binary: `body.scrub` it before handing unknown
  text to the model. There is no size limit: don't read an endpoint you don't trust to be small.
- `json` parses the body on each call and raises `HttpError` ("not JSON: …") when it isn't JSON.
- **One error type.** `Samagotchi::Plugin::HttpError` means the request didn't complete: refused, timed out, DNS,
  TLS, reset, a malformed response, a bad compressed body, or `json` on a body that isn't JSON. No raw `Errno`,
  `Net::` or `Zlib` error escapes (the original is the error's `cause`). The message says what and where
  (`"POST 127.0.0.1:9000: connection refused"`), never headers or a body. `Samagotchi::Plugin::HttpCancelled`
  (a subclass) means the call was cancelled.
- `http_proxy`, `https_proxy` and `no_proxy` are honoured as for chi's model calls (loopback is never proxied).
  chi's own `User-Agent` is always sent: yours is replaced.
- **Stop.** A call made for the turn (a tool, a hook's handler) stops when the turn is stopped, and a call inside an
  init task when chi shuts down; a call from your own thread, a `chi.service` or an anytime command has only its
  timeout unless you pass `cancel:`. After the turn has ended (an `:after_turn` or `:session_end` hook of a
  stopped turn) a call is not cancelled by that stop. A service's start block counts as the service's even when its
  first `value` comes from a handler.
- **The log.** Each call writes one `http` line to the debug log: INFO (ERROR when it fails) with `bundle=`,
  `purpose=plugin`, the method, the URL **without its query**, the status and the time. Never headers or bodies.
  A plugin that polls a dead service therefore logs an ERROR per poll.

**Streaming: `ctx.http.stream`** (chi 0.183.0 or newer: guard it with `ctx.http.respond_to?(:stream)`). The block
gets a `Samagotchi::Plugin::Http::Stream` as soon as the headers are in:

```ruby
ctx.http.stream("POST", url, body: JSON.generate(question), headers: { "Accept" => "text/event-stream" }) do |res|
  next "the service answered #{res.status}" unless res.ok?   # status and headers before any body

  res.each_event do |event|                  # event.type ("message" by default), event.data, event.id
    break event.data if event.type == "done" # leaving the block closes the connection
  end
end
```

- `res.status`, `res.headers` (as `Response`'s), `res.ok?`; then the body, read **once**, by one of
  `res.each_event { |event| … }` (Server-Sent Events), `res.each_chunk { |bytes| … }` (the raw pieces as they arrive),
  `res.body` (the rest, read to the end) or `res.json` (`res.body` parsed). After one has read it, another read gives
  nothing (`body` is `""`).
- **Leaving the block closes the connection**, however it is left: its end, `break`, `return`, a raise (which goes on
  to you as it is). That is how you stop early or keep a total deadline of your own: `timeout` is per read here too,
  so a stream that sends something every few seconds runs as long as the server likes.
- Errors as for `request`: before the block, and **from inside** a read once it started (`HttpError`, `HttpCancelled`
  on a Stop); a 4xx or 5xx is handed to the block. No retries. The log line is one `http` `stream` line, whatever way
  the block was left.
- The SSE reader: fields `event`, `data`, `id`; several `data:` lines join with `"\n"`; lines starting with `:` are
  comments; an event is yielded at its blank line (one cut off by the end of the body is dropped, one without `data` too).

`ctx.http` is experimental until 1.0, like the test kit.

## Secrets: `ctx.secrets`

What a bundle keeps that must not sit in a plain data file: tokens.

```ruby
ctx.secrets.get("linear")                 # => String or nil
ctx.secrets.set("linear", json_string)    # => true
ctx.secrets.delete("linear")              # => true if there was one
ctx.secrets.update("linear") { |old| new_or_nil }   # read-change-write under a lock; nil deletes
ctx.secrets.backend                       # => :file (:memory in the test kit), for a status line
```

- Per bundle: bundle `mcp`'s `linear` and another bundle's `linear` are different secrets. A name matches
  `/\A[a-z0-9][a-z0-9._-]{0,63}\z/` and doesn't end in `.tmp`; a value is a String of at most 16 KB (encode JSON yourself). Anything else
  raises `ArgumentError`, whose message never holds the value. chi never logs a value, nor shows it in `inspect`.
- Where it is: one file per secret, `$XDG_STATE_HOME/samagotchi/plugins/<bundle>/secrets/<name>`, mode 0600 in a
  0700 folder, written whole. On macOS too: the login Keychain can't take a value through `/usr/bin/security`
  without it showing in a process list (its stdin mode cuts a line at about 4 KB and its prompt at 128
  characters), so chi doesn't use it for these.
- `update` holds an exclusive lock on the secret for the whole block, across processes: two workers refreshing the
  same token don't each spend the refresh token, the second one's block gets the first one's new value as `old`.
  `set` and `delete` take the same lock (kept apart from the values, in `secrets/.locks/`). A `set`, `delete` or
  `update` of the same secret inside its own `update` block raises `ArgumentError` at once (it would wait for
  itself): return the new value from the block. The wait has a deadline (`timeout:`, default 30 s), after which it raises
  `Samagotchi::Plugin::Secrets::Busy`. A store failure (the disk, permissions) raises
  `Samagotchi::Plugin::Secrets::Unavailable`, naming the store and the secret's name only.
- No caching: `get` reads the file each time. Keep the token in memory and read it again on a 401.
- What protects the file: a participant's turn never reads chi's state dir, and System 1 never answers for it.
  chi's own model is kept off it too ([Protected paths](guardrails.md#protected-paths)): `read`, `write`, `edit` and a
  plugin tool's `targets:` paths under `plugins/<bundle>/secrets/` are denied, and a shell command that names that
  folder asks the user once. That is an accident guard, not a sandbox: a command that doesn't name the folder (one
  that `cd`s there first, a variable, a script) still reads it, as the owner's own processes can.
- On a participant's turn (`ctx.turn_author` set) a plugin runs with the owner's power, so `ctx.secrets` works
  there. Using a token you already have is the same as a stdio server's env secret today; don't start a sign-in on
  a participant's turn.
- `chi bundle uninstall` leaves `plugins/<bundle>/` in place, secrets included. Offer a command that forgets them
  (`ctx.secrets.delete`).
- In the test kit `ctx.secrets` is in memory: `bundle.set(secrets: { "linear" => "..." })` (or `host:` on load)
  seeds it, `bundle.secrets` reads what the plugin kept. A bundle's specs never touch the disk for it.

Needs chi 0.183.0 (`ctx.respond_to?(:secrets)`).

## Sign-in: `ctx.sign_in`

Send the session's owner to an address and get back the address the browser was sent to. OAuth is the first use;
core knows nothing of OAuth but one check (`state`, below).

```ruby
flow = ctx.sign_in(title: "Sign in to Linear", button: "Open sign-in page", timeout: 300) do |redirect_uri|
  authorize_url(redirect_uri)        # the bundle builds it; it holds its own state / PKCE
end
flow.card_id        # the card core showed; the bundle replaces it with its result
flow.redirect_uri   # "http://127.0.0.1:53123/callback"
Thread.new do
  result = flow.wait  # blocks: => {"code"=>"…", "state"=>"…", "iss"=>"…"} (the callback's query), or nil
  next ctx.card(id: flow.card_id, title: "Sign-in failed", body: flow.outcome.to_s) unless result

  token = exchange(result["code"])   # check iss / error yourself
  ctx.secrets.set("linear", token)
  ctx.card(id: flow.card_id, title: "Signed in to Linear")
end
flow.outcome        # :done, :timed_out, :cancelled, :stopped (the worker leaving), nil while waiting
flow.cancel
```

What the user sees: a card with the title, one button that opens the address in a new tab (the terminal prints it
whole), and the line "If the browser ends on a page that doesn't load, copy that page's address and run
`/callback <address>`."

- `ctx.sign_in` returns at once; `flow.wait` blocks, so call it on a thread of your own (a session command must not
  sit for minutes). `timeout:` is 60..900 seconds (default 300); `port:` asks for a fixed port when the provider's
  registered redirect address is exact (a taken one raises `ArgumentError` naming it); `path:` defaults to
  `/callback`. A block that raises, an address that isn't an http(s) one a card takes, or one without `state`
  (below), raises and leaves nothing open.
- The browser comes back to a listener on `127.0.0.1` only, in the worker: it answers `GET <path>?…` and nothing
  else (a 404, and the wait goes on), reads at most 8 KB within 5 s per connection, reads several connections at
  once (a silent one, such as a browser's preconnect, never holds the callback up; one that breaks is dropped
  alone), answers the callback with a static "Signed in. You can close this tab." page and stops listening. Should
  the listener fail anyway, its port closes and the flow ends `:cancelled`. A browser on another device
  ends on that address, which doesn't load there: the user pastes it with `/callback` ([cli.md](cli.md)), which
  settles the flow the same way.
- Your address must have a `state` query parameter, a fresh random one per sign-in: `ctx.sign_in` raises
  `ArgumentError` (and leaves nothing open) when it hasn't, since without it any local process, or a page in the
  owner's browser, could finish the flow with its own code. A callback whose `state` differs is ignored, browser or
  pasted. Check everything else (`iss`, `error`) yourself.
- On `:done` core leaves the card for you: replace `flow.card_id` with your result, as a command's card is
  replaced. On `:timed_out`, `:cancelled` and `:stopped` core replaces it ("Sign-in timed out" / "Sign-in
  cancelled", no button). The flow's cards are never a running turn's.
- A flow never outlives its worker: an exit, a restart or a crash's shutdown stops it, its card replaced first, so a
  card a later worker loads never offers a dead sign-in. An idle exit waits for a waiting flow.
- A flow is tied to no turn by default: the session's Stop doesn't end it (`flow.cancel` and its timeout do). To let
  Stop end it, pass `cancel:` a `Samagotchi::CancellationController`, the flow polls it (about once a second) and ends
  `:cancelled` with the cancelled card. A tool that signs in mid-turn passes `ctx.cancel_controller` read on its own
  thread (a tool's is its turn's); a session command between turns has none (`nil`, the default).

  ```ruby
  chi.tool "linear_search", "…", params: {} do |args, ctx|
    flow = ctx.sign_in(title: "Sign in to Linear", cancel: ctx.cancel_controller) { |uri| authorize_url(uri) }
    result = flow.wait            # on the turn's thread: Stop ends it (nil, flow.outcome == :cancelled)
    next "sign-in #{flow.outcome}" unless result
    # …
  end
  ```
- No one to ask: a one-shot run (`ctx.frontend == :one_shot`), a `:generation_progress` handler, and any call once
  the worker has begun to leave (a command still running at an exit, a thread of yours) get a flow that is
  `:stopped` already (`wait` → nil), with no card and no port.
- The pasted address holds a one-time code: chi shows the line as `/callback …` in every event, UI and log. Best
  effort is enough there: the code is single-use and, with PKCE, useless without the verifier that never leaves the
  worker. chi logs the address's host and path only (an authorize address can carry a login hint).
  A `/callback` line is always the command, never a message: one with more lines is refused (one line only), and
  one that can't run as a command (with images, from a delegate, a schedule or a plugin) is refused, not sent to the
  model. A trailing `#fragment` is dropped. The shared prompt history (history.json) keeps no `/callback` line, a
  `/cut` or `/queue` one in the terminal neither; a chi web older than 0.183.0 in front of this worker does record
  one sent from its page.
- A participant never sees the card (their view has no cards) and can't send `/callback`; a parent agent's
  `chi answer` can't either. Don't start a sign-in on a participant's turn (`ctx.turn_author`).
- In the test kit `ctx.sign_in` opens no port: `bundle.sign_ins` lists the flows (`title`, `address` the block
  built, `redirect_uri`, `card_id`, `outcome`), `bundle.complete_sign_in("code" => "c1", "state" => "…")` and
  `bundle.fail_sign_in(:timed_out)` settle the newest.

Needs chi 0.183.0 (`ctx.respond_to?(:sign_in)`).

### A whole bundle: sign-in-echo

`spec/fixtures/sign_in_echo_bundle` (chi's own specs test it the way a bundle's spec would): `/echo-login` sends you
to a provider's page, keeps the code the browser brings back with `ctx.secrets` (it exchanges nothing: a real
bundle trades the code for a token there), and replaces the card; the `echo_token` tool reads it back.

```ruby
# The sign-in-echo bundle (spec fixture, docs/plugins.md "Sign-in"):
# /echo-login sends you to a provider's sign-in page, keeps the code the
# browser brings back as a secret (it exchanges nothing), and the
# echo_token tool reads it back.
require "securerandom"
require "uri"

class Plugin
  def initialize(settings)
    @authorize = settings.fetch("authorize_url", "http://127.0.0.1:9100/authorize")
  end

  def register(chi)
    chi.command "/echo-login", "sign in to the echo provider" do |_args, ctx|
      state = SecureRandom.hex(16)
      flow = ctx.sign_in(title: "Sign in to Echo", button: "Open sign-in page", timeout: 300) do |redirect_uri|
        "#{@authorize}?#{URI.encode_www_form(redirect_uri: redirect_uri, state: state)}"
      end
      next "sign-in needs the web or a terminal" if flow.outcome == :stopped

      # flow.wait blocks: never on the command's thread.
      Thread.new do
        result = flow.wait
        if result && result["code"]
          ctx.secrets.update("echo") { result["code"] }
          ctx.card(id: flow.card_id, title: "Signed in to Echo", body: "The echo_token tool reads it.")
        end
      end
      nil
    end

    chi.tool "echo_token", "Read back the code the echo sign-in kept", params: {}, label: "reading" do |_args, ctx|
      code = ctx.secrets.get("echo")
      code ? "signed in: #{code}" : "not signed in (run /echo-login)"
    end
  end
end
```

Its spec, on the kit:

```ruby
bundle.command("/echo-login")
state = URI.decode_www_form(URI(bundle.sign_ins.last.address).query).to_h["state"]
bundle.complete_sign_in("code" => "C1", "state" => state)
wait_for("the code") { bundle.secrets["echo"] }
expect(bundle.tool("echo_token")).to eq("signed in: C1")
```

## Other sessions: `ctx.sessions`

```ruby
id = ctx.sessions.fork(messages: ctx.messages + [{ role: "user", content: q }, { role: "model", content: a }],
                       title: "btw: #{q}")
ctx.sessions.send(id, "go on from here")
ctx.sessions.send(id, "then the docs", delivery: :queue)  # after its running turn
ctx.sessions.read(id)      # => {id:, title:, status:, parent_id:, running:, messages:}  (title: its /title, else its preview; messages as ctx.messages gives hidden ones)
ctx.sessions.children      # => [{id:, short_id:, state:, branch:, last_reply:, reported:, ...}]
ctx.sessions.stop(id)      # one of this session's own children
ctx.sessions.waiting_schedules(id)  # => [{id:, title:}]  this child's enabled schedules
ctx.sessions.list(changed_since: nil)  # => [{id:, title:, updated_at:, archived:}]  this project's saved sessions, including a moved marked project's old ones
ctx.sessions.present_ids   # => ["3f2a9c1e-…", …]  every saved session's id
```

- `fork(messages:, title: nil, prompt: nil)` starts a child session in its
  own worker, from these messages, in this session's folder and model. It
  shows in every list as a child of this one (`↳ parent`), and the user can
  attach to it. It returns the child's id.
  - Without `prompt:` the child waits idle. With one, it runs it as its first
    turn, and counts against `session.max_children` (like `delegate`).
  - `title:` is its preview: what the lists show for it (else the prompt, or
    the first user message). It stays after the first turn; it is not a
    `/title` of its own (see [Session titles](sessions.md#session-titles)).
  - An image a message names is copied into the child. One whose file is
    gone is dropped, with `[image x.png was not copied]` in its message.
  - Hidden or masked entries of `ctx.messages` go as the model read them,
    unmarked; a dropped step's entries are left out, and a turn that held one
    starts with no saved drawing. The child never holds the original.
  - This session's movable attached context goes too, with a note naming it
    (see [Movable context](context.md#movable-context)).
  - A child chi won't start raises `Error` with chi's reason: the session's
    model is gone from the config, or its toolkit is a config kit with an
    invalid `groups:` (`toolkit.kits`, `Toolkit.check_new!`).
- `send(id, text)` sends a user message to a session (an id or a unique
  prefix); it runs as a turn, and an idle session is woken. A session its
  owner stopped or archived is not: `Error` (`session_stopped` /
  `session_archived`), nothing sent; nor one being deleted (`session_deleting`) or held by a transition right now
  (`link_continued`, `transition_busy`: try again in a moment). It waits up to
  5 s for the session's worker, so call it from an anytime command or a
  thread of your own, never from a tool or hook of a running turn. A
  session a `--non-interactive` one-shot has can't take it.
  - A running turn takes it at its next step. `delivery: :queue` runs it as
    a turn of its own after that turn instead (as `/queue TEXT` does; to an
    idle session it simply runs). A plugin never cuts the running turn's
    thinking: `delivery: :cut` raises `Samagotchi::Plugin::Sessions::Error`,
    as does an unknown value. A worker older than queueing refuses a queue
    (it would steer): `Error` with its reason; nothing is sent.
- `read(id)` gives a session now: from its worker when one runs (with a
  running turn so far, `running: true`), else as saved. `messages` has no
  system prompt.
- `children(all: false)` lists this session's children, newest first, as
  frozen Hashes: `{id:, short_id:, title:, state:, waiting:, live:,
  delegate:, cwd:, branch:, last_reply:, last_reply_at:, reported:,
  updated_at:, archived:}`.
  - `state` is `waiting` (a question or approval is open; `waiting` says
    which), `running`, `failed` (the last turn failed or the worker
    crashed), `stopped`, `done` (the last turn ended with a reply) or `idle`.
  - `delegate` is true for a `delegate` child, false for a fork. Archived
    children are listed only with `all: true`.
  - `branch` is the branch checked out in the child's folder (read from its
    `HEAD`, a short sha when detached; nil outside git). `last_reply` is the
    first line of its newest reply, and `reported` says whether this session
    was already given that reply (a delegate report or a wait).
  - It reads every session's file: call it on demand, not in a loop.
- `stop(id)` stops one of this session's own children, as
  `chi sessions stop` does, and waits up to 2 s for its worker to let go. It
  returns the child's id. Any other session raises.
- `waiting_schedules(id)` answers the enabled schedules whose target is
  +id+ (the same target predicate the tick uses: a chain's end, a same-mode
  session, a hand-continued link too), as Hashes `{id:, title:}` — the
  ones a stop of +id+ leaves waiting (every tick skips them while it is
  stopped). Own children only; an id that is not a child, a corrupt file or
  an unreadable store is no schedules, never a raise. An older chi has no
  `waiting_schedules`: guard with `ctx.sessions.respond_to?(:waiting_schedules)` and
  degrade (the note just names no schedule).
- `list(changed_since: nil)` lists this project's saved sessions
  (`ctx.project.root`'s, or its `ctx.project.key` for a marked project after a move, never a copied folder's; a session in no project lists the ones in none),
  newest updated first, archived ones included, never a scratch or test_run
  one: the listing `SessionStats.summaries` gives (reflect's counts read it
  too). Each file is parsed, so call it from your own thread, not every
  turn; `changed_since:` (a Time) parses only the files written after it.
  Read a row's messages with `read(id)`. `present_ids` is every saved
  session's id from the file names, nothing parsed (~2 ms): what an index of
  sessions keeps rows for (the knowledge bundle drops a deleted session's
  with it). Both need a chi newer than 0.194.0 (`chi bundle check` warns
  below that).
- Each raises `Samagotchi::Plugin::Sessions::Error` with the reason.

## Attached context: `ctx.context`

```ruby
ctx.context.attach(url: "https://github.com/acme/app/pull/42", why: "branch feat/x has open PR #42")
ctx.context.attach(name: "ci", cmd: "bin/ci-status", why: "this branch's CI", every_seconds: 120)
ctx.context.list  # => [{name:, scope:, why:, hint:, fetched_at:, error:, provider:, summary:}]
ctx.context.snapshots  # => [{name:, scope:, session_id:, hint:, revision:, fetched_at:, text:}]
ctx.context.decline(url: "https://github.com/acme/app/pull/42")    # => "pr-42"
ctx.context.propose(url: "https://github.com/acme/app/pull/42", title: "#42 Make the thing", mentions: ["#42", "feat/x"])
ctx.context.candidates  # => [#<data Candidate name="pr-42", url="https://…", title="#42 Make the thing", …>]
ctx.context.withdraw("pr-42")  # => true
ctx.context.left_behind  # => [#<data Left name="notes", hint="…", from="3f2a9c1e-…">]
```

[Attached context](context.md) for the session the plugin runs in: chi runs
the source's command every so often in the session's worker, and the model
gets a note when its text changes.

- `attach(url:, name: nil, why: nil)` goes through an installed bundle's
  provider (below); `name:` and `why:` replace the provider's.
  `attach(name:, cmd:, why: nil, hint: nil, every_seconds: nil)` attaches a
  command of the plugin's own. A source of that name already attached stays
  as it is. It returns the name, or nil when the user removed that name (or
  that URL) from the session: a plugin doesn't attach it again until the
  user adds it (`ctx.context.declined?(name, url: nil)` says so, by the
  name or by the URL). `force: true` is for the user's own explicit choice
  (a click on the plugin's card): it attaches anyway and clears the
  declined marker, by the name and by the URL. `movable: true|false` says
  whether a continue or a fork takes the source to the new session (by
  default a command source does; see [Movable context](context.md#movable-context)).
- `decline(url:)` or `decline(name:)` marks the source declined in this
  session, as the user's removal does: `attach` skips it from then on. With
  `url:`, the name and hint come from the bundle's provider (`name:`
  replaces the name). It returns the name. A source attached already stays
  attached (`chi context rm` removes it).
- `propose(url:, title:, name: nil, describe: nil, mentions: [])` or
  `propose(name:, cmd:, title:, describe: nil, mentions: [])` records a
  [candidate](context.md#candidates): a source proposed for this session,
  not attached. chi attaches it when the session's owner mentions one of its
  `mentions` in a prompt (the matching rules are in context.md), with the
  why "you mentioned …". `title` is what a person reads (no probabilities or
  place facts: "#42 Make the thing"), `describe` more of it. A candidate of
  that name stays as first proposed (a worker restart proposing again
  changes nothing). Nothing is proposed (nil) for a
  source attached already (its name or its URL, at any scope), or for one
  the user removed from the session. A new candidate that an owner prompt
  already in the session mentions is attached at once: an init task's
  proposal usually lands while the first turn runs, and that turn's prompt
  still counts (its note comes with the next turn).
- `candidates` lists them (`ContextSources::Candidate`: `name`, `url`,
  `cmd`, `title`, `describe`, `mentions`, `proposed_by`, `at`), by name.
  Whether one is attached or declined is never stored on it: `chi context
  ls` and `/context` derive it from the session's sources and declined
  markers. `withdraw(name)` takes a candidate back (true when there was
  one); a source attached from it stays attached. Neither an attach nor a
  decline removes a candidate; deleting the session does.
- `left_behind` (read-only) lists what the continue that started this
  session left with the previous link ([Movable
  context](context.md#movable-context)): `ContextSources::Left` values with
  `name`, `hint` (the last pushed one, else the source's) and `from` (the
  previous link's id); `[]` for a session that isn't a continue's.
- The source is the session's (not the project's), marked
  `added_by: plugin:<bundle>`. It is plugin code, so it isn't asked about as
  the agent's `chi context add --cmd` is.
- `list` gives the session's sources, its own then its project's (`[]` before
  the session has an id or its file is saved: a command before the first turn). `hint` is the
  one the last text gave (else the source's), `summary` that text's summary
  (nil before any text; chi 0.63.0).
- `snapshots` (read-only) gives the latest texts of this project's sources
  and of the sources this project's sessions keep as their own (including old
  sessions after a marked project moves, matched by its memories key, not a copied folder's; a session in no project: the sessions in none), project ones first, then by session id
  and name; `session_id` is nil for a project's. A source with no text yet
  is left out, and it never runs a command. It reads every snapshot file, so
  call it from your own thread (the knowledge bundle's context source does).
  Needs a chi newer than 0.194.0 (`chi bundle check` warns below that).
- Two attaches of one source at once (a double click) both return its
  name.
- `attach`, `decline` and `propose` raise
  `Samagotchi::Plugin::AttachedContext::Error` with the reason (no session
  yet, no provider for the URL, a bad name).

The [github-pr bundle](bundles.md#the-github-pr-bundle) proposes the branch's PR from
a quiet `chi.init` task.

## Peers: `ctx.peers`

```ruby
ctx.peers.link("claude")         # => #<data PeerLink peer="claude", address="/tmp/…sock", paired_at="…", from="…"> or nil
ctx.peers.left_behind("claude")  # the previous link's pairing, in a continue's new link; else nil
ctx.peers.message("claude", 12)  # => #<data PeerMessage serial=12, text="…", summary="…", wake=true, re="s-ab12cd", at="…"> or nil
ctx.peers.message("claude", 3, box: "1a2b3c4d") # box: the note's box, or the continued session's id8 (its mailbox)
ctx.peers.last_message("claude") # the newest message still in the mailbox, or nil
ctx.peers.here("claude")         # the live Claude Code sessions of this project that announced themselves (PeerHere)
ctx.peers.elsewhere("claude")    # the live ones of other projects (PeerHere, its cwd); [] when this session's project can't be told
ctx.peers.pair("claude", address: "/tmp/…sock", from: "…", peer_session: "…") # => PeerPaired (status :paired, or a refusal)
ctx.peers.unpair("claude")       # => PeerUnpaired (unpaired:, waited:): ends the pairing and the wait
ctx.peers.outbox_add("vibe", address: "peer-id", ref: "s-ab12cd", kind: "question", title: "title", text: "text")
ctx.peers.outbox("vibe")         # outgoing messages with state, turn and timestamps
ctx.peers.outbox_clear("vibe")   # clear this session's outgoing messages and flags
ctx.peers.wait("claude", app: "Claude Code") # this session waits 10 min for one (app: the waiting chip's name); .waiting(name): the wait (stale? until_at)
ctx.peers.claim("claude")        # takes the wait before pairing against it (nil: none to take); .release(claim)
ctx.peers.claimed?("claude")     # another pairing holds the wait right now (a pair then writes nothing)
ctx.panes.find(pid: 1234)        # the kitty window a pid runs in (title, cwd), or nil
ctx.panes.show(pane)             # brings it to the front: only when ctx.user_typed? (else raises)
ctx.panes.open(command: argv, cwd: dir, title: "…") # a background kitty tab: a PaneRef; only when ctx.user_typed?
ctx.panes.open(command: argv, cwd: dir, title: "…", in: :pane) { |placed| … } # next to this session's chi terminal, else a tab
ctx.panes.alive?(ref)            # its window is still there
ctx.panes.paste(ref, text, enter: true) # one bracketed paste, then Enter: only when ctx.user_typed? (false: gone)
ctx.peers.stop_waiting("claude", mark) # ends the wait #wait returned, only while it is that one
ctx.user_typed?                  # this command was typed or tapped by a person at a UI (never chi send or a tool)
```

For a peer collected by hooks, `outbox_add` refuses when 20 messages wait or the whole hand-over exceeds
`Plugin::Peer::MAX_CHARS`: it raises `ArgumentError`, whose message is the reason. Unpair clears the outbox; a continue copies unconfirmed messages as waiting.

What a peer bundle reads of its peer's side of the session (the mailbox,
[peers.md](peers.md)): the pairing (`address` nil: the peer answers only) and
the peer's messages. The peer says through `chi peer`, and the worker takes
the messages; a pairing from chi's side goes through `pair` (the same writer
as `chi peer pair`, its refusals), against the peers that announced
themselves here (`here`, or in other projects, `elsewhere`: pair one of those only under `ctx.user_typed?`, [internals/peers.md](internals/peers.md#who-is-here-peerpresence))
and the session's wait (`wait`, `claim`). `ctx.panes`
([internals/panes.md](internals/panes.md)) finds a pid's window; its `show`,
`open` and `paste` act as the user on their screen, so they run only under
`ctx.user_typed?` (else `Plugin::Panes::NotTyped`), which is also what gates a
write to another agent's settings. `open` raises
`Samagotchi::Panes::Unavailable` when no kitty answers ("kitty isn't running or
`kitty.listen_on` isn't set"), its one refusal. With `in: :pane` (the next chi:
on 0.194.0 the keyword is an `ArgumentError`, and so is any value but the
symbols `:pane` and `:tab`, a string too) it opens a window next to this
session's attached chi terminal in kitty, in that terminal's tab, and a
background tab when there is none (a start from chi web with no TUI attached,
a TUI outside kitty), that tab is in kitty's stack layout, or kitty refuses
the launch there; the block, when given, gets a `Plugin::Panes::Placed`:
`kind` `:pane` or `:tab`, and `why` a tab when a pane was asked for, in words
for your reply. The return is the same `PaneRef` either way. Keep a `PaneRef` in your own
session state (`ctx.session_dir`), never in the mailbox; `ctx.panes` takes a ref
only on a socket `kitty.listen_on` names, and a caller checks what runs in the
window before it pastes. The seam is an accident guard: no tool call, `chi send`,
agent, participant, schedule, delegate or plugin path reaches it. A wait that runs out fires
`:peer_wait_ended` between turns ([hooks.md](hooks.md#hook-events)). A continue copies the pairing to the new
link, so its `link` is the previous link's pairing as it was; `left_behind`
is the one the previous link keeps (the copy's source; an older chi left the
new link unpaired). Needs the next chi.

### Context providers in the manifest

A bundle can turn URLs into sources for every process, without loading
plugins (`chi context add URL`, `ctx.context.attach(url:)`):

```yaml
# manifest.yml
scripts:
  pr_context.rb: sha256:…        # scripts/pr_context.rb in the bundle
context_providers:
  - match: '\Ahttps://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)'
    name: 'pr-\3'               # \1… are match's groups; the result must be a source name
    cmd: '{ruby} {bundle_dir}/scripts/pr_context.rb {url}'
    why: GitHub PR               # optional
    every_seconds: 300           # optional, at least 30
context_group: PRs               # optional: the web's one chip for two or more of its sources
```

- `scripts:` are files in the bundle's `scripts/` folder. Install copies them
  into the installed bundle (`<memories>/.bundles/<name>/scripts/`) and
  records their sha256; a script changed afterwards fails the source's
  fetch until the bundle is reinstalled. `rake bundles:sha` refreshes their
  lines in a shipped bundle.
- The first installed bundle (by name) whose `match` matches the URL makes
  the source. `{url}` is the part `match` matched, shell-quoted, filled in
  when the source is attached; `{bundle_dir}` stays in the stored command
  and becomes the installed bundle's folder each time it runs, so an
  upgrade moves nothing. `{ruby}` becomes the Ruby chi runs on (a `ruby` on
  the PATH may be another one, such as macOS's 2.6).
- A bundle whose `requires_chi` this chi doesn't meet provides nothing:
  `.resolve` and `.any?` skip it (logged once per process per bundle and
  version), and a source already attached to one — before a chi downgrade,
  say — is refused by name, as a changed script is.
- The command follows [the contract](context.md#the-command-contract).
- `context_group:` (optional, one per bundle: a source records its bundle, not
  which provider made it) is a label of 1–16 characters on one line; anything
  else is refused at install and by `chi bundle check`. With it, two or more
  of the bundle's sources in a session are one chip in the web's session bar,
  `PRs 3 · 2m`, that lists them ([Attached context](context.md)); without it
  they never group. It is read from the installed bundle's kept
  `manifest.yml` when the list is read, so sources attached before the label
  existed group as soon as the bundle that names it is installed.

## A guard

```yaml
# manifest.yml
guard: true
```

The bundle guards the session (loop-guard, cost-cap), so chi always loads it. **Set it on every bundle that guards:** a
plugin that only denies in an ordinary `before_tool_call` hook looks like any other to chi, and without the key a user
can leave it out of a session. With it, config.yml's `bundle.on_demand`
([configuration.md](configuration.md#bundles-on-demand)) can't leave it out. chi also always loads a bundle whose
plugin is `required: true`, has a fail-closed hook, declares an audience (`chi.audience`) or a late tool source
(`chi.tool_source`): these need no key. `guard:` changes nothing else: when the plugin fails to load, no tool call is
denied (that is `plugin: required: true`). An older chi ignores the key.

## Block renderers

A bundle can draw a fenced code block as a picture in chi web's answers: the model writes ```` ```mermaid ````, the
page shows the drawing. No tool, no plugin code in the web server: chi web runs no plugins, and a reloaded page must
draw after the worker has gone, so JS draws and Ruby only routes and serves.

```yaml
# manifest.yml
scripts:
  draw.js: sha256:…               # scripts/draw.js in the bundle
block_renderers:
  - lang: mermaid                 # a fence's first word, downcased: [a-z0-9_+-], at most 32
    load: [draw.js]               # scripts: keys, loaded into the frame in this order
```

- `load:` names files under `scripts:`, so they install and check as any script does (`chi bundle check`,
  `rake bundles:sha`), and one changed after the install isn't served until the bundle is reinstalled; a `--dev`
  install's links aren't checked. A bundle with no memories installs fine, but `chi bundle build` still needs one:
  it refuses with "No memories to build".
- The first installed bundle (by name) with a language draws it. A bundle whose `requires_chi` this chi doesn't meet
  draws nothing.
- `chi-ui` is reserved: chi draws it itself (inline widgets, [internals/inline-widgets.md](internals/inline-widgets.md)),
  so a manifest that lists it is refused.
- **What it needs of the page:** `web.markdown` on (a default-off setting, and the commonmarker gem). With it off a
  fence has no language in the page and nothing draws, though a hint in the bundle's prompt section still reaches
  the model: say so in the bundle's README.
- **Where it draws:** the owner's page only, in answers and closed steps. Participants' pages, cards, question
  replies, a lead-in bubble, delegate reports and the doc viewer show the source, and so does the terminal.
- **The script's side:** the last file calls `chi.defineRenderer({ init, render })`. `init()` (optional, may be async)
  runs once; `render(source, theme)` returns the SVG as a string, or a promise of one. Throw to keep the block as
  source (the model's diagram is wrong: chi may ask it for a fixed one). **Regions:** when `chi.features?.regions` is
  true (an older chi's frame takes a string only, so check it), `render` may return
  `{ svg, regions }`: the diagram's parts, so the picture viewer can make them tappable. A region is
  `{ kind: "node" | "group" | "edge" | "note", id, label, box: [x, y, w, h], points, from, to }`: `id` the source's
  own name, `label` the text shown, `box` and `points` fractions of the picture (0..1); `box` is required but for an
  edge, whose optional `box` is its label's; an edge has 2..16 `points` along its line and, when the bundle can name
  them, the ids of its ends in `from` and `to`. A region with nothing to call it by (no `label` and no `id`; an
  edge, no `label` and not both ends) isn't tappable. Two regions with one kind and id (a sequence participant's top and
  bottom box) select together. Past 600 regions none are taken; chi cleans and caps the rest
  ([internals/block-renderers.md](internals/block-renderers.md#regions)), and uses them as text and numbers only.
  An object without a string `svg` is the bundle's own bug: the block stays source with its line, and no fix is
  asked of the model. Returning no object (`undefined`, a number) is a failed render as before, which chi may ask
  the model to fix. A measuring failure should return the SVG with no regions, never throw. `theme` is `{name, bg, panel, text, muted, border, accent, font}`, from the page's tokens. The script runs in
  a sandboxed frame with no cookie and no access to the page, and the CSP closes its network, but for WebRTC (what the
  frame holds, the diagrams it rendered, could leave that way). The SVG is shown as an `<img>`, so its scripts, links
  and remote images don't run: it has to stand alone (no `foreignObject`, every namespace prefix bound) and stay under 50,000 px a
  side and 100M px. Over that, or if the image doesn't decode, the block stays source. The
  layers and the residual risk are in [internals/block-renderers.md](internals/block-renderers.md).

## Pages

A bundle can ship [pages](pages.md): Ruby scripts the page runner runs, listed under `pages:` (from chi 0.189.0).

```yaml
# manifest.yml
scripts:
  schedules.rb: sha256:…          # scripts/schedules.rb in the bundle
pages: [schedules.rb]             # scripts: keys named NAME.rb: the page NAME
```

- Each is a `scripts:` file, so it installs and checks as any script does, and one changed after the install runs
  nothing until the bundle is reinstalled (a `--dev` install's links aren't checked).
- chi web lists them from the install records, running no plugin. The first installed bundle (by name) with a page
  name has it; a bundle whose `requires_chi` this chi doesn't meet has none.
- The owner's own `NAME.rb` in the pages folder replaces a bundle's page, and a bundle's page can't be removed but
  by uninstalling the bundle ([Pages from a bundle](pages.md#pages-from-a-bundle)).
- The script is a page script like any other: `page`, `ui`, `runtime` and `param` ([pages.md](pages.md)). A page that
  uses `param` sets `requires_chi` to the release that has it: on an older chi `param` is a `NameError` and the run
  fails with it. The shipped
  schedules bundle is the example (`lib/samagotchi/bundles/schedules/`); the reflect bundle
  (`lib/samagotchi/bundles/reflect/`) is a second, with `settings:` its page reads through `runtime.settings`.

## A terminal command

**Experimental**: it may still change, but by adding. A bundle can bring a command of its own, a Ruby script that
`chi bundle run NAME [words…]` runs in the user's terminal:

```yaml
# manifest.yml
scripts:
  tool.rb: sha256:…               # scripts/tool.rb in the bundle
  tool_parts.rb: sha256:…         # what it requires
command: tool.rb                  # a scripts: key named NAME.rb; or {file: tool.rb}
```

```ruby
# scripts/tool.rb
require_relative "tool_parts"
exit ToolParts::Command.new(args, runtime).run
```

- **No session and no engine**: it runs on chi's Ruby in the `chi bundle run` process, in the folder it was typed in,
  with the terminal's own stdin and output, and with no time limit. `exit N` is the exit status.
- **`args`** are the words after the bundle's name, unread by chi (`--help` and `--force` too): the script parses them.
- **`runtime`** is what it may read of chi. Both are seen at the top level of that one file only: hand them to your
  classes. A file it requires defines plain top-level constants, so put them in a module named after the bundle.
  - `runtime.chi`: how to start this chi from outside a shell (an app, a login item): `argv` (chi's own arguments go
    after it), `env` (the variables it needs to find its files, where set) and `source_dir`.
  - `runtime.host_keys(config_home:)`: the API keys the hosts of that config.yml name: `name`, `hosts`, `state`
    (`:keychain`, `:shell_only`, `:unset`) and `store_command`. Never a key's value.
  - `runtime.launch`: what the macOS desktop helper's launch file says. It is there for the
    [desktop bundle](bundles.md#the-desktop-bundle).
- **What is checked**: the whole bundle must be as installed. `chi bundle run` refuses, in one line and with exit 1, a
  bundle that isn't installed, one this chi is too old for, a manifest.yml or any script that changed since the
  install, and a bundle with no `command:`. An error the script raises is one line too, exit 1; Ctrl-C is 130.
- An older chi ignores `command:` and loads the rest of the bundle; other keys of a `command:` mapping are ignored the
  same way (`chi bundle check` names them).

## Panels

**Experimental**: the shape may still change. A bundle can declare what chi web's bars show of it, under `panels:`
in its manifest. chi web reads them from the installed manifest and runs no plugin, so they show on every session at
once after an install or upgrade, with no worker; uninstalling the bundle removes them. The page draws them:

- A `session_bar` panel is a chip in the owner's info bar (its `label`, its `title` as the tooltip; a phone's ⋯: a
  row named by its `title`, the chip's words after it without a repeat of the title). The panels' chips fold into ⋯
  together, before the working set's and the memories' chips.
- A text panel (`blocks:`): a tap opens its title and its `text` blocks as a bundle chip's card body.
- A view panel (`view: /command`): a tap opens a panel that asks the session's private command of that name and draws
  its reply (`ctx.reply`: its rows, buttons, forms and a secret shown once); a button or a form in it runs its own
  command, and the panel shows that command's reply. Opening it never starts the session: with no worker the panel
  says so and offers Start (a session that started before the bundle was installed: Restart). The chip's words, dot
  and look are the bundle's own while the session runs (`ctx.panels`, below), the manifest's `label` otherwise.
- A `participant_bar` panel's line takes the place of "chi acts under the owner's rules" on the participant's bar
  (a desktop's, two lines at most).

```yaml
# the participants bundle's manifest.yml
panels:
  - name: share
    slot: session_bar            # the owner's info bar (phone: the ⋯ menu)
    label: participants          # the chip's words until the bundle says its own
    title: Participants
    view: /participants          # a private command of this bundle that needs no field
  - name: rules
    slot: participant_bar        # a participant's bar
    visible_to: participants.view
    blocks:
      - text: chi acts under the owner's rules
```

- At most 3 panels. `name` follows a chip's rules (lowercase letters, digits and `-`, at most 40), once each.
- `slot` is `session_bar` or `participant_bar`. `label` (at most 40) and `title` (at most 200) are one line each.
- `blocks:` or `view:`, not both. `blocks`: 1 to 6 `text:` blocks (markdown, at most 4000 characters, rendered as a
  card's body); a `session_bar` text panel needs a `label`. `view`: `/name`, a `session_bar` panel with a `label` and
  no `visible_to` (the owner's). `chi bundle check` checks that it names a private command of the bundle
  (`chi.command(private: true)`) that needs no field (each one optional or with a `default:`): a view is asked with
  no values. `view:` needs a chi newer than 0.205.0: an older one refuses the manifest at install (and shows no panels of a
  bundle installed already).
- A `participant_bar` panel is one `text:` block of one plain line (at most 80, served as written: no markdown) and
  needs `visible_to`.
- `visible_to` names one bundle privilege, `<this bundle>.<action>` (the shape `chi.tool(privilege:)` takes; another
  bundle's is a manifest error). Without it only the owner sees the panel. A participant sees a panel only when their
  role holds the privilege (`Web::Roles::BUNDLE`: a participant holds `participants.view` only).
- A bad `panels:` is a manifest error at install and in `chi bundle check`; an installed bundle's bad key reads as no
  panels. `chi bundle check` lists each panel and who sees it (`panel share (session_bar; seen by: owner)`) and each
  privilege `visible_to` names (`privilege participants.view (held by: owner, participant)`). In the test kit
  `bundle.panels(seen_by: :owner)` (or `:participant`) gives the panels that role sees.
- An older chi ignores the key (`unknown-key`); the release that reads it is its `requires_chi` floor.

### A view panel's chip: `ctx.panels`

While the session runs, a bundle says its view panel's chip words, and asks an open panel to ask again (needs a chi
newer than 0.205.0, as `view:` does):

```ruby
ctx.panels.set("share", label: "2 participants", title: "Participants: Alex, Sam (here now: Alex). Open the list.",
                        dot: Time.now + 120, state: :ok)
ctx.panels.refresh("share")   # an open panel asks its view again (its rev rises)
ctx.panels.remove("share")
ctx.panels.list               # => this bundle's words by panel name
```

- `label:` (required, one line, at most 40), `title:` (the tooltip), `state:` (`:ok`, `:warn`, `:error`) as a chip's.
  `dot:` is `true` / `:on` (on), `:off` (a grey dot), nil (none), or a Time: on until then, grey after (the page
  works it out at each draw).
- `refresh` bumps the panel's `rev`; a page with that panel open asks the view once more, unless the panel shows a
  secret (the link shown once stays) — so a bundle may refresh after its own action. An open form keeps what is typed.
- The words are kept in the session's folder (`panels.json`) and announced to the open tabs as a chip's change; chi
  web shows them only while the worker runs, and a worker removes the file as it starts (an earlier run's words are
  never this run's): say them again at start (a hook such as `:participants_changed` fires at the first look).
- Same rules as `ctx.chips`: `set` returns whether it changed anything, nothing with no session yet. In the test kit
  `bundle.panel_words` gives this bundle's words by panel name, as stored.
- A name that isn't one of the bundle's `session_bar` panels in its manifest raises `ArgumentError` (a typo would be
  drawn nowhere). Where the manifest isn't at hand (a bundle run from a source folder, not installed) only the name's
  shape is checked; the test kit checks against the bundle's manifest.

## Message actions

**Experimental**: later chi may add to it. A bundle can put a button on an answer in chi web, under
`message_actions:` in its manifest. The page draws it in the row under each finished answer, left of Revise. A tap
puts a chip over the message box that names the answer; the user types and presses Send, and chi runs the bundle's
command with the answer's turn id and the text. The bundle ships no page code, and chi web reads the buttons from the
installed manifest with no plugin loaded. Only the owner sees them.

```yaml
# the btw bundle's manifest.yml
message_actions:
  - name: aside                  # lowercase letters, digits and -; once per bundle
    on: answer                   # required; the only place now
    label: Ask aside             # one line, at most 20 characters
    title: Ask a side question about this answer    # the tooltip; optional, at most 200
    command: /btw about {turn}   # one line; {turn} is its last word
```

- The command gets one text: the words of `command:` with `{turn}` replaced by the turn's id, a newline, then what
  the user typed (it may have more lines, and is never empty): `about <turn id>\n<text>`.
- The command is this bundle's own, public, `anytime: true` (a button works while a turn runs) and has no `params:`.
  It shows its answer itself, as a card for example. When it isn't registered, the page says so and the user's text
  stays in the message box. Once the worker took it the box is emptied: a `CommandError` it raises later is shown as
  any command's error is.
- `ctx.messages(through: turn_id)` is the conversation up to the end of that turn, so the answer is the last one in
  it. It raises `Samagotchi::Plugin::CommandError` when the turn isn't in the conversation, has no answer, or the user
  hid its answer from the model; let it raise, its words are the command's error.
- At most 3 buttons per bundle. A wrong value of a key above is a manifest error, as `panels:`' is.
- An entry with an `on:` or a key this chi doesn't know is left out, with a warning at install; the bundle's other
  buttons stay. `chi bundle check` reports it as an error, and checks the command. Its row for a good one:
  `message-action … button aside (on: answer): Ask aside`.
- Which answers: the last one of a turn that ended, in the version on screen when it was revised. Not the running
  turn's, a stopped turn's or a turn chi started by itself.
- A session that runs since before this chi, or before the bundle was installed, shows the button off, with "restart
  this session to use Ask aside" as its tooltip.
- The user hides buttons with [`web.hidden_message_actions`](configuration.md): a bundle, one button or `all`. The
  command typed by hand still works.
- In the test kit `bundle.message_actions` gives the buttons (`name`, `on`, `label`, `title`, `command`), and
  `bundle.command("/btw about t1\nwhy?")` runs one's line on the messages of `bundle.set(messages: [...])`.
- An older chi ignores the key (`unknown-key`); the release that reads it is its `requires_chi` floor.

## Start commands

**Experimental**: later chi may add to it. chi web's start page has no session, so it doesn't know a bundle's
commands. `start_commands:` in the manifest names the ones it offers there while you type `/`:

```yaml
# the cost-cap bundle's manifest.yml
start_commands:
  "/cap": "cap this session's cost: /cap 5"
```

- The rule for one: with words after it, it sets up the session or starts its work, and the start page has no control
  for it. A pick writes `/cap ` into the message box; the user types the rest, and Enter makes the session and runs the
  command there.
- The key is the command's name, the value its line in the list: one line, at most 120 characters. End it with an example
  that starts with the name (`/cap 5`): the page shows it when the name is sent with nothing after it.
- At most 3 per bundle. A wrong value is a manifest error. `chi bundle check` reports a command the bundle doesn't
  register, or a private one, as an error; its row for a good one is `start-command … /cap: cap this session's cost: /cap 5`.
- Not offered: a bundle that `bundle.on_demand` leaves out of new sessions, and one of chi's own command names.
- An older chi ignores the key (`unknown-key`), so a bundle needs no higher `requires_chi` for it.

## Stable for bundles

Bundles normally use only `chi.*` and `ctx`; the constants, helpers and manifest
keys below are the rest of the surface they may use. A change to any of them gets
a CHANGELOG line and bumps the shipped bundles that use it. Anything else under
`Samagotchi::` is internal. The whole surface, call by call and keyword by keyword, is
`spec/fixtures/plugin_api_surface.txt` in chi's repo: generated from the code, its first lines say what it leaves out.

**How a stable name goes away:** a stable name, keyword or event key is removed only after one release in which it
still works. That release's CHANGELOG has a line that names its replacement. A renamed event key is sent under both
names for that release. Names marked **experimental** may change without this.

**New API ships with its first caller:** a `chi.*` or `ctx.*` method arrives in the same change as a shipped bundle
that calls it, or for a real external bundle that does. No method on the chance that someone will want it.

**Stable**

1. `Samagotchi::Plugin::Api` / `chi.*` and `ctx` as documented above (`ctx.cost`'s and `ctx.usage`'s values by their methods), including
   `Samagotchi::Plugin::ToolResult`, `Samagotchi::Plugin::CommandError`, `Samagotchi::Plugin::ReloadRefused`,
   `Samagotchi::Plugin::ModelError` (and its
   subclass `Samagotchi::Plugin::ModelCancelled`),
   `Samagotchi::Plugin::Service::Stopped`, `Samagotchi::Plugin::Sessions::Error`
   and `Samagotchi::Plugin::AttachedContext::Error`. `ctx.http` and its
   `Samagotchi::Plugin::HttpError` (with the subclass `HttpCancelled`) and
   `Samagotchi::Plugin::Http::Response`, `Http::Stream` (what `ctx.http.stream` yields) and
   `Http::SseReader` (its SSE reader, `SseReader.new.feed(bytes) { |event| … }`, for an `each_chunk` loop that checks
   a deadline of its own) are **experimental until 1.0**, like the test kit. So are `ctx.secrets`' errors,
   `Samagotchi::Plugin::Secrets::Busy` and `Samagotchi::Plugin::Secrets::Unavailable` (a bundle rescues them by name).
   `Samagotchi::Plugin::ConversationError` (what `ctx.conversation` raises where it can't edit), and the values its
   calls return by their members (`entries`' rows: `ref`, `kind`, `turn`, `tokens`, `tail_tokens`, `state`, `text`,
   `tool`; `edit`'s and `restore`'s: `batch`, `stored`, `restored`, `refused`, `freed_tokens`, `tail_tokens`,
   `dry_run?`, `changed?`, `cost`).
   What a block is handed is stable too: the service of `chi.service` (`value`, `on_stop`, `process=`, `running?`, `state`,
   `stop`), the votes on `event[:guardrail]` (`deny!`, `ask!`, `allow?`, `ask?`, `deny?`, with the keywords
   [hooks.md](hooks.md) shows), and a message's `role:` and `content:`, always there, and `kind:`, there sometimes. The other
   keys of a message stay chi's own.
   `ctx.panels` is experimental with [Panels](#panels), and `ctx.messages(through:)` with
   [Message actions](#message-actions). `ctx.reply` returns a `Samagotchi::Plugin::Reply`: a bundle
   returns it from its command and never names the class (only a test reads its `rows`, `actions`, `secret`).
2. `Samagotchi::Plugin::Peer` as a base class. A subclass defines `post`,
   `check_hint!`, `paired_lines`, `transport_line`, `peer_dir` and
   `setup_paragraph` (optionally `skill_substitutions` and `skill_installed`), and sets `PEER`, `BUNDLE`, `NAME`,
   `APP`, `COMMAND`, `TOOL`, `TOOL_DESCRIPTION`, `TOOL_PARAMS`, `READ_TOOL`, `USAGE`, `STATUS_CARD`, `SKILL_CARD`,
   `LEGACY_INBOX`, `LEGACY_OUTBOX` and `SCRIPTS_DIRS` (`INLINE_CHARS` has a default). These
   constants are read as `self.class::X`. It declares the peer (`chi.peer PEER`), the send tool and
   `<peer>_read` (a long message by its number, paged), and sends to the pairing's address
   (`ctx.peers.link`). The base names each send: `Peer.send_id(kind, title, text, salt)` (`s-` and 6 hex
   of SHA-256 over the args as given and the send's salt: the tool run's `ctx.tool_id`, a random one for a
   `/<peer>` command's, so each send has its own id; a nil salt gives an older chi's id, over the args alone) is the
   message's second line (`ref: <id>`), the tool row's `peer` ref (display only, no actions; computed from the args
   and the run's id before the call runs, a two-arg `refs:`, so a send that then fails has it too) and the last
   send's `id`; the peer's answer names it (`chi peer say --re`).
   Successful sends and transport failures are recorded in the session's peer exchange log; the answers are the
   mailbox's messages. The log does not enter the model's context.
   A subclass that writes a hook for the other program puts `hook_chi` in it: the chi to run there, as a full path
   quoted for the shell. The file may be missing until a session's worker has started.
   See the [claude-peer](bundles.md#the-claude-peer-bundle) and
   [codex-peer](bundles.md#the-codex-peer-bundle) bundles.
3. `Samagotchi::Tools::ToolIndex::Tool` and `Samagotchi::Tools::ToolIndex::Group`
   values, `Samagotchi::Tools::ToolIndex.schema_note` and
   `Samagotchi::Tools::ToolIndex.spec_tokens` (used by the mcp bundle).
4. `Samagotchi::Tools::Execute::NAME`, `TIMEOUT_PREFIX`, `HANDED_OVER` and
   `Samagotchi::Tools::Execute.timeout_seconds`.
5. `Samagotchi::TaskFiles::TASKS_DIR` and `EXIT_CODE_FILENAME` (require `samagotchi/task_files`).
6. `Samagotchi::AtomicFile.write`, `Samagotchi::Log.warn` /
   `Samagotchi::Log.debug`, `Samagotchi::Config.get`,
   `Samagotchi::VERSION`, `Samagotchi::CancellationController` (`new`, `cancel!`: what `cancel:` takes) and
   `Samagotchi::GitEnv::UNSET` (a spawn env: a bundle's own git, or gh, asks about the folder it names, not the repo
   a hook's or `rebase --exec`'s environment names).
   For a command your bundle starts and stops itself:
   - `Samagotchi::ProjectEnv.spawn_env` (require `samagotchi/project_env`): the Hash to lay over the env of a command you
     start for the session, as `execute`'s commands get it: the project's env, without chi's own Ruby and Bundler
     settings. A nil value unsets the key. Outside a session's worker there is no project env, only the second part.
   - `Samagotchi::ProcessGroup.stop(pgid, grace:, poll:, stopped:, wait:)` (require `samagotchi/process_group`) stops a
     command you started with `pgroup: true`, with the process groups it started: TERM, up to `grace` seconds, then KILL.
     It asks `stopped` (default: the process is gone) every `poll` seconds and waits with `wait` (default: a sleep). True:
     it stopped without the KILL. A group that is gone is no error; a `pgid` that isn't an Integer above 1 raises
     `ArgumentError`. `kill_wait:` is how long it waits after the KILL (1 s); `walk: false` leaves the other groups alone.
7. **The manifest schema**: the manifest's keys and shapes, as [A bundle with a plugin](#a-bundle-with-a-plugin)
   and [bundles.md](bundles.md) document them — `name`, `version`, `scope`, `description`, `files`, `hooks`,
   `trust_level`, `plugin`, `requires_chi`, `requires_chi_next` (shipped bundles only: the release tooling
   reads it, chi doesn't), `needs`, `scripts`, `context_providers`, `context_group`, `block_renderers`, `pages`, `panels`
   (**experimental**: [Panels](#panels)), `message_actions` (**experimental**: [Message actions](#message-actions)), `start_commands` (**experimental**: [Start commands](#start-commands)), `includes`, `session_settings`, `settings`,
   `command` (**experimental**, with its `runtime` and `args`: [A terminal command](#a-terminal-command)). Those are `BundleManifest::KEYS`; `BundleManifest::SINCE` is the chi release each
   key or shape first worked in, and the docs don't copy it — the code is its truth.
   - A key keeps its meaning. A new key gets a `SINCE` entry and a CHANGELOG line, and an older chi says
     it ignores it (`unknown-key`).
   - A later chi reads every key an earlier chi installed: the install keeps the bundle's `manifest.yml`
     ([Trust](#trust)). One installed before chi kept manifests reads what its install recorded until it is
     upgraded.
   - A bundle declares its floor with `requires_chi`, and an install below it is refused (`--force` aside).
     There is no `api_version:`.
   - `block_renderers:`, the frame's `chi.defineRenderer` and `chi.features` (`regions`: `render` may return
     `{ svg, regions }`) ([Block renderers](#block-renderers)) are part of it. Neither is Ruby, so the scan below doesn't see them.
   - `pages:` and the page script DSL a bundle's page (or anyone's) is written in: `page`, `ui.text` / `ui.table` /
     `ui.walk`, `param` ([Parameters](pages.md#parameters-choices-on-the-page): from chi 0.201.0), and `runtime`:
     `runtime.schedules`, `runtime.sessions(project:, days:)` with the names of what they return (their rows too),
     `runtime.launch_dir`, `runtime.settings`, `runtime.data_dir`, and `Samagotchi::Pages::Runtime::Unreadable`, what a read
     raises that can't be done ([pages.md](pages.md#reading-chis-data-runtime)). `runtime.turn_excerpts`,
     `runtime.follow_ups`, `runtime.guard_blocks` and `runtime.turns` are **experimental**. In the list of the surface these names start with
     `page.`; `chi bundle check` reads the page scripts against them, as it reads a plugin's calls.

`Samagotchi::Testing::Boundary::ALLOWED` is the checked copy of items 1-6 and `Pages::Runtime::Unreadable`,
and `Boundary::EXCEPTIONS` the per-bundle list of what each shipped bundle
(and its specs) reaches beyond it, each with why. A name may stay there for
good: a public call comes when a second bundle needs it, or when that bundle is to leave chi's repo. `spec/samagotchi/testing/boundary_spec.rb`
fails on a reference in neither (docs/testing.md). In `chi update`'s re-check of
an installed bundle the same scan warns only for a name this chi no longer has
(`Boundary.gone?`): a reference that still resolves gets no row.

**Used by shipped bundles today, but internal** (may change without notice; a
bundle that needs one should ask for an API instead):

- `Samagotchi::Guardrails::ShellLex`.

## Testing a bundle (experimental)

`samagotchi/testing` loads a bundle the way chi does and records what it does at chi's edges, so a test
needs no fake `chi` or `ctx`. It is **experimental**: it may change in any release before 1.0.0 and is not
part of "Stable for bundles".

```ruby
require "samagotchi/testing"

bundle = Samagotchi::Testing::Bundle.load("path/to/my-bundle", settings: { "every" => 3 },
                                          host: { session_id: "s1", cwd: Dir.pwd })
bundle.fire(:after_turn, status: "completed")            # → the event, after the hooks; a key or a kind of value chi never sends in it raises
answer = bundle.after_turn([{ role: "model", content: "See JIRA-1" }])   # with chi's own event[:present] and event[:refs]
answer.shown                                             # the text a UI shows (nil: unchanged); answer.refs: the checked refs
bundle.question_asked("Fix JIRA-1?", question: { question: "Go?" })   # → the refs, as chi's seams fire it
event = bundle.before_tool_call_event({ name: "read", path: "a.txt" }, params: "read a.txt")
bundle.command("/mine stop")                             # → what the command returned
bundle.command("/tone x", confirm: true)                 # sent from a web tab or a TUI: ctx.cache_confirm may ask
bundle.command("/team", values: { "action" => "cap" })   # params: by name, as a form sends them; a ctx.reply comes back as a Plugin::Reply
bundle.panels(seen_by: :owner)                           # the manifest's panels: a role sees; bundle.panel_words: what ctx.panels said
bundle.recorder.grants.add(name: "Alex")                 # ctx.grants on a double (Grants, above): .calls, .terms =, .usage =
bundle.set(history: true, context_tokens: 900)           # a model reply to restart (ctx.cache_confirm), its size
bundle.set(model_names: %w[tiny box:gemma gemma])       # ctx.model_names (default: model_name and its id)
bundle.prompt_text                                       # the prompt sections' text, as a build runs them
bundle.widgets.map(&:error)                              # their ```chi-ui blocks as chi web reads them (nil: it draws); or a text's
bundle.tool("my_tool", path: "a.txt")                    # → the text the model reads (no guardrails: the handler as given)
bundle.tools["my_tool"].participant                      # what the pair boundary reads (:allow, :deny; a privilege: tool reads :deny)
verdict = bundle.tool_call({ name: "execute", content: "rm -rf /" })
verdict.deny?                                            # a real Guardrails::Verdict (votes: verdict.votes)
bundle.toolkit_tools("my-kit").declared                  # the tools a session on that toolkit declares (.left_out: the rest); add: as --tool
bundle.notices.map(&:text)                               # also cards, steers, stops, generation_stops, questions
bundle.questions.last.effects                            # an ask_user's tags as given: { "Continue" => :spend }
bundle.answer({ selected: "yes" })                       # the next ask_user's answer
bundle.model_answers << "a summary"                      # the next ask_model's answer
bundle.judgments.answer("progress", noul: 0.9)           # ctx.judge's answer from now on; question: for one of several, or a block given the state
bundle.judgments.fail("progress")                        # a failed backend; mode("progress", "off"), no_host("progress") too
bundle.judgments.wait                                    # judge_later's threads and blocks are done
bundle.judgments.asks.last.state                         # the asks that reached System 1: name, state, questions, cancel
bundle.judgments.runs("progress").last["asked"]          # the runs as chi saves them; labels("progress"), acted_lines("progress") too
bundle.sessions.on(:children) { |all:| [] }              # ctx.sessions, scripted and recorded
bundle.http.stub(:post, "http://127.0.0.1:9000/classify", json: { label: "safe" })   # ctx.http, never the network
bundle.set(running: false)                               # the session's values: cwd:, messages:, cancelled: …
bundle.set(declared_tools: %w[read])                     # ctx.declared_tools (default: every tool, as on full)
bundle.set(cost: 2.5)                                    # ctx.cost: reported USD, or { reported:, estimated:, side:, known: }
bundle.chips["cap"]["label"]                             # ctx.chips, in memory; bundle.chip_writes counts the changes written
bundle.set(usage: { tool_calls: 40, active_ms: 600_000 }) # ctx.usage: { turns:, tool_calls:, tool_calls_by_tool:, steps:, active_ms:, tool_ms_by_tool: }
bundle.set(turn_author: "p:p_0123abcd")                  # a participant's turn: ctx.turn_author, and author: on every event
bundle.set(conversation: entries)                        # ctx.conversation's entries (chi's message shape, the system prompt first)
bundle.conversation                                      # after the edits: each edited entry with its edits, as chi stores it
bundle.edit_answers << :allow                            # the next llm-context-edit / -wipe ask's answer (default: Deny); bundle.edit_asks: the asks
bundle.set(turn_interactive: false)                      # ctx.turn_interactive? (default true: the owner's turn from a screen)
bundle.set(session_settings: { "cap" => 1 })             # the session's --set values (Bundle.load takes session_settings: too)
bundle.tool_loads.last.names                             # ctx.load_tools calls; set(load_tools_staged: [...]) limits what they stage
bundle.context_sources.map(&:added_by)                   # the session's own sources as ctx.context.attach stored them (cmd, title… too)
bundle.pair_peer("claude", address: "/tmp/c.sock")       # a peer's side, as chi peer pair writes it (ctx.peers.link); address: nil answers only
bundle.peer_says("claude", "VERDICT OK", summary: "s")   # a message in the mailbox, as chi peer say writes it (ctx.peers.message)
bundle.announce_peer("claude", session: "c1…", address: "/tmp/c.sock")   # a peer open here, as chi peer announce lists it (ctx.peers.here); cwd: another project's
bundle.unpair_peer("claude")                             # chi peer unpair; bundle.peer_registry.names: the chi.peer declarations
bundle.audience(:participant).sees(events: [...])        # what a role sees through the bundle's chi.audience (below)
bundle.audience(:participant).probe                      # => [] when no probe leaks a key block, a secret, a tool's output
bundle.shutdown
```

- **Real seams.** The plugin loads through `Plugin::Loader.register_file` (the real `chi` API and a real `ctx`),
  into registries that already hold chi's own
  commands and tools: a name chi has fails the load as it would in chi. `tool_call` runs a real
  `Guardrails::Gate` (context and targets computed for the call; `verdict:` starts from one with a vote in it): the
  bundle's hooks vote, then its own `guardrails/*.yml` rules, in config.yml's `guardrails.mode`.
  Only the edges are recorded: the session (`Testing::Host`), the hook helpers (`Testing::Runtime`),
  `ctx.sessions`, `chi.init` tasks (`bundle.run_inits`) and `chi.replace_tools` sets
  (`bundle.apply_staged_tools!`). No sha256 or `requires_chi` check: it loads the source as it is.
- **Values as chi sends them.** `bundle.fire` and `bundle.after_turn` refuse a value of a kind chi never sends in that
  event, and say what it sends: `after_generation's response: is String, not {id: 1}`, `after_turn's status: is
  "completed" or "canceled", not "ok"`. Each entry of `messages:` needs symbol keys, a `role:` of `"user"`, `"model"`,
  `"system"` or `"tool_response"` (an answer's is `"model"`, never `"assistant"`) and a String `content:`; `kind:` is a
  String when it is there, and the other keys aren't looked at. The kinds are `Hooks::Payloads::VALUES` ([hooks.md](hooks.md#hook-events)).
  A test may leave keys out, and give nil where chi sends nil (`prompt:` on a continue).
- **More:** `bundle.plugin` (the instance `register` ran on, for its own methods), `bundle.declarations` (the
  `chi.*` calls `register` made, in order, as made), `bundle.namespace`, `bundle.hook_names(event)`,
  `bundle.run_inits`, `sandbox.save_session(cwd:, parent:)` (a saved session's id, for `host: { session_id: }`: what
  `ctx.context`, `ctx.peers` and `ctx.delegate?` read; `parent:` makes it a delegate child), `sandbox.worktrees` (a real
  git repository with two linked worktrees, and a plain folder, made on the first call: `main`, `one`, `two` and `plain`,
  for `host: { cwd: }`; it needs a chi newer than 0.226.0), `sandbox.log_records(event)`
  (what `ctx.log` wrote: `level`, `event`, `fields`), `sandbox.chi_executable` (this chi as `chi` on `PATH`, for a
  script that calls it), `sandbox.write_memory(name, text, scope:)` / `memory_dir`, `sandbox.fake_executable(name,
  body)` (first on `PATH`).
- **An audience** (`chi.audience`): `bundle.audience(role)` is a `Testing::Audience`, pure (no Bridge, no
  thread). `sees(events:, messages:, owner:)` runs the owner's events (symbol keys, as the Engine notifies them;
  start with a `turn_started`: core's text guard is blind until a turn boundary), a session's finished turns and the
  turn state at an attach through what a worker runs, core's input filter for the role, the bundle's projector, then
  core's text guard, never-list and gate, into the bundle's fold; it returns `events`, `items`, `state`, `seed` and
  `include?(text)`. `audience.author` is the viewer's stamp for their own turns. `probe` runs
  `Testing::AudienceProbes` (a key block over two chunks and over a turn's two replies, the owner's secret over
  two chunks, a tool's arguments and output; each with text it must show, so showing nothing fails) and returns the
  ones that failed (`probe`, `leaked`, `missing`). Not covered: drawings, a join mid-turn, a poison.
- **Waiting:** `wait_for(what, timeout: 5, seen: nil) { … }` polls the block until it is truthy and returns that
  value, or raises `Samagotchi::Testing::Waiting::TimedOut` ("timed out after 5 s waiting for <what>", plus
  `; last saw: <value>` from the `seen:` callable). `join!(thread, what)` and `pop!(queue, what)` are
  `Thread#join` and `Queue#pop` with that deadline and message; `wait_until { }` returns the block's last value
  instead of raising, for a wait whose timeout is fine; `process_gone?(pid)`; `time_bound(seconds, below: nil)`, a
  wall-clock upper bound scaled the same way and kept under `below:` (the unscaled deadline it tells apart from). Every deadline is multiplied by
  `SPEC_TIME_SCALE` (default 1, at least 1; chi's CI sets 2), so a slow runner gets headroom.
- **Model notes:** `sandbox.model_notes_for(model_id, small: nil, cwd: nil)` lists the model notes chi would load
  into the prompt for a bare model id (`deepseek/deepseek-v4.1-flash`, no host prefix), from the sandbox's
  memories (an installed bundle's included), matched as chi matches them: each `models:` glob against the id and
  its model key; `small:` says whether the model counts as small for a `small` entry (nil: chi's own rule). The
  notes come in prompt order, and each answers four methods, its whole contract: `name`, `scope` (`"system"` or
  `"project"`), `chars` (the body's length) and `body` (what the prompt carries, the `models:` line left out). `sandbox.model_note_limits` gives the sizes chi
  warns over (`note:`, `total:`).
- **`ctx.http` is faked.** `bundle.http` is the server: you stub it and read its requests. The client is
  `bundle.ctx.http`: hand that one to an object of your plugin that takes a client (`MyClient.new(http: bundle.ctx.http)`);
  `bundle.http` has no `get` and no `stream`. `bundle.http.stub(method, url_or_regexp, status: 200, headers: {}, body: nil, json: nil,
  error: nil) { |request| … }` answers it: a String URL matches exactly (query included), a Regexp the full URL, later
  stubs win, and a stub answers every matching call (a block that counts makes a sequence). `error: :refused` or
  `:timeout` raises the `HttpError` the real client would; `bundle.http.requests` lists what the plugin sent
  (`method`, `url`, `headers`, `body`, `json`) and `bundle.http.unmatched` what no stub answered. A request no stub
  answered raises `Samagotchi::Testing::UnstubbedRequest` (not an `HttpError`, but a plugin may rescue it anyway) and
  **fails the test at teardown** (RSpec and Minitest adapters: after the cleanup, and only a test that passed), so a
  spec can't reach the network. With plain `Bundle.load` there is no teardown: check `bundle.http.unmatched`.
  `bundle.set(cancelled: true)` makes a call without `cancel:` raise `HttpCancelled` (and `ctx.cancel_controller` a cancelled controller). For `ctx.http.stream`,
  `events:` (an Array of `{ data:, event: nil, id: nil }` or plain Strings for `data`, served as `text/event-stream`)
  and `chunks:` (Strings, the body in those pieces) answer it; a `body:` / `json:` stub answers a stream as one chunk,
  and an `events:` stub answers a plain request with the events' SSE text. A block may return them too.
- **`ctx.cost`** is zero and known unless the test sets it: `bundle.set(cost: 2.5)` (reported USD), a Hash of the
  parts (`reported:`, `estimated:`, `side:`, `known:`; `total` is reported + estimated) or a callable giving either,
  called at each read (a counting lambda shows whether the bundle read it).
- **`ctx.usage`** is zero unless the test sets it: `bundle.set(usage: {...})`, a Hash of the parts (`turns:`,
  `tool_calls:`, `tool_calls_by_tool:`, `steps:`, `active_ms:`, `tool_ms_by_tool:`; zeros for the rest, an unknown
  part raises; `tool_calls` defaults to the sum of `tool_calls_by_tool`, `active_ms` to the sum of
  `tool_ms_by_tool`) or a callable giving one, called at each read.
- **`session_settings:`** (on `Bundle.load` and `bundle.set`) are the session's own `--set` values for the bundle,
  keys its manifest lists in `session_settings:` (another key, or a value of another type than the manifest gives
  it, raises `ArgumentError`, as chi refuses it). `ctx.settings`
  lays them over `settings:` through chi's own `Context#settings`; the plugin's `initialize(settings)` gets
  `settings:` only. `bundle.set(session_settings:)` moves the session to a new id (`test-session-2`, or the
  `session_id:` given beside it): chi never changes them within a session, and builds `ctx.settings` once per id.
- **`question_asked(text, kind: "question", question: {}, cwd: nil)`** fires `:question_asked` through
  `QuestionAsked.fire`, as chi's two seams do: a step whose text is `text` asks a question (or `kind: "approval"`)
  with the `question` fields, and the refs the hooks attach come back checked (the question caps, a file ref under
  `cwd:`, default the session's folder), as the step and its pending question keep them; `[]` for none.
- **A hook that raises fails the call** (`Testing::HookFailed`, with the hook's error) where chi would log it and
  go on; `bundle.lenient { … }` collects them in `bundle.errors` instead.
- **Sandbox.** A test runs with temp config, state, data and cache homes (config.yml, memories, `ctx.data_dir`, the
  debug log), `HOME`, `CLAUDE_CONFIG_DIR` and `CODEX_HOME`, no git config of yours, no Keychain and none of your
  `SAMAGOTCHI_*` settings; `sandbox.config(hash)` writes its config.yml. A `Testing::Bundle.new` or `Bundle.load` with
  no `sandbox:` and no current sandbox enters its own, snapshots `ENV` when it is built, and restores that copy at
  `bundle.shutdown`. Build it before changing `ENV` in a test, not lazily inside a block that sets `ENV` for one example (your own
  helper, or ClimateControl); or scope the sandbox to the example with the `:bundle` tag or `Sandbox.with { … }`.
- **RSpec:** `require "samagotchi/testing/rspec"`; example groups tagged `:bundle` (a spec under a bundle's own
  `spec/` is tagged by itself) get `load_bundle(dir)`, `start_session(dir)`, `shipped_bundle(name)` and `sandbox`, each example in its
  own sandbox, its bundles shut down after it (chi's shipped bundles keep theirs in `<bundle>/spec/`,
docs/testing.md). **Minitest:** `require "samagotchi/testing/minitest"` and subclass
  `Samagotchi::Testing::Case` (the same helpers).
- **Installed, not loaded from source:** `Samagotchi::Testing::Install.run(dir, settings: {})` (or
  `bundle.install`) installs the bundle into the sandbox as `chi bundle install` does (sha256 and `requires_chi`
  checked: a bundle whose `requires_chi` this chi doesn't meet raises `InstallError` unless `force: true`)
  and loads the installed copy with chi's own loaders. It returns `warnings` (the Installer's),
  `plugin_failures` / `hook_failures` (each with the `location` in your source, `plugin.rb:12`) and `registered`
  (commands, tools, hooks per event, inits, toolkits, tool sources, peers, prompt sections, audiences, services and
  judgments). A bundle with a name chi ships installs from any folder.
  `force: true` still bypasses `requires_chi` and the Installer's file-overwrite refusals; source and record refusals remain.
- **A page** (the manifest's `pages:`): `Samagotchi::Testing::Pages.run(dir, name, params: {}, launch_dir: nil)`
  installs the bundle into the sandbox and runs the page as `chi page run` does, in a process of its own:

  ```ruby
  RSpec.describe "my-bundle's report page", :bundle do
    it "counts the notes" do
      sandbox.config("bundles" => { "my-bundle" => { "title" => "Notes" } })   # runtime.settings
      FileUtils.mkdir_p(sandbox.data_dir("my-bundle"))                         # runtime.data_dir
      File.write(File.join(sandbox.data_dir("my-bundle"), "notes.txt"), "one\ntwo\n")
      run = Samagotchi::Testing::Pages.run(File.expand_path("..", __dir__), "report", params: { days: 14 })
      expect(run).to be_ok, run.error
      expect(run.blocks.first["text"]).to eq("Notes: 2")
    end
  end
  ```

  The answer has `ok?`, `title`, `blocks` (as stored: `"type"`, then `"text"`, or `"columns"` and `"rows"`), `error`
  (the failure's message; `title` and `blocks` are then the last good run's), `lines` (what `--format lines` prints),
  `json` (the stored page) and `stderr`. A page the bundle doesn't have raises. `launch_dir:` is the script's
  `runtime.launch_dir`; chi's own files the page reads (`sessions/`, `schedules.json`) go under `sandbox.state_dir`.
  Each call installs the folder as it is then. `Testing::Pages.list(dir)` gives each page's `name`, `bundle` and
  `state` (`:never_ran`, `:ok`, `:failed`); `Testing::Pages::MAX_TEXT_BYTES` and `MAX_OUTPUT_BYTES` are chi's limits.
- **Whole turns** (what the model is sent next, a steer in the conversation, a card after the turn):
  `start_session(dir, settings: {}, messages: [])` installs the bundle into the sandbox as `chi bundle install` does,
  loads it in a real session and closes that after the test. The test writes what the model answers; chi's own loop,
  tools, hooks and guardrails do the rest, with no model and no network:

  ```ruby
  it "says so when no example ran" do
    sandbox.fake_executable("rspec", "echo '0 examples, 0 failures'")
    session = start_session(File.expand_path("..", __dir__))
    answer = session.turn("run the specs", answers: [{ tool: "execute", args: { command: "rspec" } }, "done"])
    expect(answer).to eq("done")
    expect(session.steers.map(&:text)).to include(/ran 0 examples/)
  end
  ```

  - `turn(prompt, answers:)` runs one turn to its end and returns the answer's text (nil: the turn was stopped). Each
    time the model is asked it gives the next answer: `"text"`, `{ text:, thinking: }`, or `{ tool:, args: }` for a
    tool call. An answer can be a callable, called at that moment and returning `"text"` or an answer hash; a callable
    returning another callable raises `ArgumentError`. Call `turn` again for the next turn.
  - `command(line)` runs a bundle command through chi's command road, between turns or from a callable while a turn
    runs. Anytime and private commands work mid-turn; it returns a String, `Plugin::Reply`, or nil. Unknown or core
    commands, a non-anytime command mid-turn, command failures, and unanswered questions raise. A handler that does not
    finish within 10 seconds raises instead of hanging the test.
  - **The tools are real.** A scripted `execute` runs its command on your machine, in `sandbox.work_dir`: put a fake
    one on `PATH` (`sandbox.fake_executable`). A command still running after 120 s goes on as a task, as in chi, and
    may outlive the test.
  - `messages` (the conversation, in chi's message shape), `steers`, `cards` (as `bundle.cards`, with `:in_turn`:
    false for one shown between turns; `wait_for("the card") { session.cards.any? }`), `notices` (as `bundle.notices`:
    `text`, `level`, `hook`, `fallback_for`; chi's own lines are among them, with another `hook`), `requests` (what the model was
    sent each time: `messages`, each `{ role:, content:, tool_calls: }` with the content as plain text, and `tools`,
    their names), `model_answers` and `model_requests` (`ctx.ask_model`), `http` and `sessions` (the doubles
    `ctx.http` and `ctx.sessions` reach, as a loaded bundle's).
  - `settings:` is the bundle's part of config.yml, added to what `sandbox.config` wrote. `messages:` is the
    conversation before the first turn.
  - **It fails, never waits.** `Testing::LiveSession::Unscripted`: the model was asked more often than `answers:`
    has, a finished turn left answers over, or the turn asked the user something (its text is in the error; an
    approval is a question too). A question asked between turns is raised by the next `turn` or at the test's end.
    `HookFailed`: a hook raised. A plugin that doesn't load fails `start_session` with chi's own words.
  - Without RSpec or Minitest: `Samagotchi::Testing::LiveSession.start(dir, …)`, and `#close` when done.
  - For one hook, command or tool, `load_bundle` is shorter and faster.
- **From the command line:** `chi bundle test [PATH]` runs a bundle's `test/**/*_test.rb` (or `spec/`) on the
  Ruby and lib chi runs on, and `chi bundle check [PATH] [--fix]` runs `Install` (and the manifest, sha and
  `requires_chi` checks) in a sandbox ([cli.md](cli.md#writing-a-bundle-new-test-check)). `chi bundle new NAME`
  writes a test to start from. `chi bundle try PATH -p TEXT` runs it against a real model for one turn
  ([cli.md](cli.md#trying-a-bundle)), and `chi bundle install --dev PATH` links it into your own sessions.

## Shutdown

When a session's worker exits (an idle exit, `/exit`, a crash, TERM), or a
`--non-interactive` one-shot ends, chi shuts the session's Engine down:

1. The idle jobs (reminders, the recap) stop.
2. The plugins' init tasks are cancelled (`ctx.cancelled?` turns true).
   They and the anytime commands still running get up to 3 seconds, all
   together, to finish, so their output reaches the UIs; an init task
   announces nothing after this.
3. The plugins' services stop, the newest first.

## Reloading a plugin

A reload evaluates the plugin in a fresh object and namespace. In-memory
instance state is therefore a cache; keep state that must survive in
`ctx.session_dir` (or another durable store). A plugin can describe its reload
policy:

```ruby
def register(chi)
  chi.no_reload "it holds a live connection; restart the session to replace it"
  chi.on_reload do |change, ctx|
    raise Samagotchi::Plugin::ReloadRefused, "a send is in flight" if busy?
  end
end
```

`chi.no_reload(why)` means that the running or new version will not be
reloaded on the fly. The reason is required, one line, and at most 300
characters. A test bundle loaded from a folder can still be taken out with
`/reload NAME --out`. `chi.on_reload` is a short, best-effort check: it runs
after the new bytes are read and hashed, on a `BackgroundThread`, and has a
fixed two-second bound. Returning allows the reload to continue; raising
`Samagotchi::Plugin::ReloadRefused` refuses it with the plugin's words. Other
errors are reported as bugs, and a late check is left to finish rather than
killed.

A reload must not leave old work running beside the new version: a long-lived
thing is a `chi.service` (stopped on reload); a job started per event either
finishes before a reload (refuse in `chi.on_reload` while it runs) or is cancelled there.

A plugin from the session's start or an install that was uninstalled since can
still be taken out with `--out` despite `no_reload`: it is the only way out.

### Services on reload

Services are started cold: the new version's services start before the old
version's services stop, and the old services are stopped in the background.
An eager service starts during the reload; a lazy service stays idle until its
first `value`. A slow stop does not hold the reload open for more than two
seconds. Keep state that must survive in `ctx.session_dir`; a service that
holds a fixed port should be lazy, or refuse a reload with `chi.on_reload`.

The new version reads `ctx.reload`, a read-only `ReloadFacts` value containing
`from`, `form` (`:installed`, `:from`, `:back` or `:to`) and `by` (`:user` or
`:agent`). It is nil at session start and when the version replaces nothing.
The reload check is only a signal: a build, cache question, or registry swap
can still refuse the version. A plugin that needs to stop a long-lived service
should use its normal `svc.on_stop` lifecycle.

## Loading, and when it fails

Plugins load when a session starts (`Engine.new`, in a worker or a
`--non-interactive` one-shot), after the config hooks. The steps are:

1. Every file of the plugin (its parts, then the plugin file) must match the sha256 recorded at install (not
   checked for a bundle installed with `--dev`); the first that doesn't fails the whole plugin.
2. chi must meet `requires_chi`. A bundle whose `requires_chi` this chi doesn't
   meet is refused at install, so this step is reached only by one installed
   with `--force` or by a chi that has since been downgraded.
3. The parts, in the manifest's order, then the file are `module_eval`'d into one new module in the bundle's
   namespace (`Samagotchi::Bundles::<bundle>`, `Plugin::Loader.namespace_for`); a failure names the file and line
   it happened in.
4. The class is built, and `register(chi)` runs.

What `register` adds takes effect only when it returns. A plugin that raises
halfway adds nothing.

A plugin that fails to load is shown on stderr at start, and in every UI as
soon as the session's UI is up (`plugins> plugin plugin.rb (bundle x) failed
to load (…)`); a UI that joins later gets it too. The rest
of chi, including the other plugins, works as usual. Unlike a required
guardrail, a plugin failure does not deny tool calls, unless the manifest marks
the plugin `required: true` (a guardrail plugin,
[`on_error: :fail_closed`](#a-guard-that-fails-closed-on_error-fail_closed)):
then it is shown with the guardrails (`plugin plugin.rb (bundle x) failed to
load (…). Every tool call is denied until it is fixed`) and every tool call is denied.

A change needs a restart, or `/reload NAME`. A running worker keeps the
plugins it started with. After an install or upgrade, a worker loads the new
code when it starts again (`chi sessions stop`, or the idle exit), or when you
type `/reload NAME` in the session (also for a bundle installed after the session started) ([cli.md](cli.md#session-commands)): it
builds the plugin from the files on disk and switches to it from the next turn
on, or says why it can't and keeps the old version. A reload handles a plugin
that registers hooks, commands (and annotations), tools, prompt sections,
toolkits, services, init tasks, a tool source, peers, judgments or audiences; a guard
(`required: true` or a fail-closed hook) still needs a
restart. Toolkit declarations are swapped atomically with the other registries:
the reload is rejected if a staged base cannot resolve or collides with another
bundle. Sessions on an affected kit confirm a prompt-cache restart when its
resolved tools, groups, or prompt changes; description-only changes do not.
What it means for your code:
- Every file's top-level code, `initialize` and `register` run before chi knows
  whether the new version is taken: a `ctx.notify` or a card made there shows
  even for a version that is then refused or only asked about. Keep them free
  of effects. `register` may run and be thrown away (a refused reload, or one
  that asks first, builds before it knows; an applied question builds again):
  start background work in `chi.service` or `chi.init`, not in `register`.
- The new version doesn't get `session_start` (a worker's first turn only);
  its `before_turn` runs at the next turn. The state it keeps in
  `ctx.session_dir` or `ctx.data_dir` is the old version's: read it as is.
- What it keeps outside chi's registries (a thread of its own, a kept `chi`,
  a sign-in flow, a `ctx.judge_later` block) is not stopped: the old version's
  classes live on until those end.
- It keeps the `bundles:` settings the session read at its start: a settings
  change still needs a restart.
- A prompt section's block runs once before the switch, on the new
  version's context, and again at every prompt build; a raise there refuses
  the version (see [Prompt sections](#chiprompt_sectionname--ctx---and-chiprompt_changed)).
- Tools the running version set at runtime (`chi.replace_tools`, say in
  `session_start`) are not the new version's declared ones: every reload asks
  first (the tools change), and after its `--to HASH --yes` they are gone
  until a restart, since `session_start` doesn't run again.
- An init task's `chi.replace_tools` after a reload changes the declared tools
  with no cache question: the reload asks only about the tools `register`
  declared.

While you work on a plugin, try it from your folder without installing it:
`/reload NAME --from PATH` loads the plugin files PATH's `manifest.yml` names
(a bundle that is installed; its rules, scripts, memories and settings are not
part of the trial), `/reload NAME --back` goes back to the version that ran
before, `/reload NAME` to the installed one; `/reload` and `/reload NAME
--list` show what runs and what this worker kept
([cli.md](cli.md#session-commands)). What it means for your code, beyond the
list above:
- A version is "good" when it loaded. A hook that raises marks its version
  failed (the line says the ways back); a tool or command that raises does
  not. Some failures never mark it: an error that isn't a `StandardError`, a
  hook that hangs, a thread the hook started, a `ctx.judge_later` block.
- A version's state is not rolled back: what a tried version wrote in
  `ctx.session_dir` or `ctx.data_dir` is what the version you go back to reads.
- A backtrace names the file in your folder, whose text may have moved on
  since that version was read: the line carries the hash, and `/reload NAME
  --save DIR` writes that version's exact files.
- The model sees each switch and the first hook failure of a version switched
  to: a context note from `plugins` (the user's answer, or the failure line
  with its ways back), from the session's first model reply on. A start
  version's hook failure stays on the screen and in the log.
- A hook already running at a switch finishes on the old version; the next
  fire runs the new one. A failure of the old version then marks it and shows
  no line.
- The versions live in the worker's memory: after a restart, an idle exit or
  a continue the session runs the installed version and says so once. A
  `chi bundle upgrade NAME` during a trial changes nothing until
  `/reload NAME`.
- The session's agent sees the same facts when it asks: `chi self plugins`
  (from its `execute`) names the trial's hash and folder, the hash on disk,
  a failed mark with the hook and its error, and the ways back; `chi self
  plugins NAME` adds the kept versions and what that plugin registered when
  its running version loaded, by name (`commands: /knowledge`, `tools: …`,
  `hooks: before_turn, after_turn`; the first 40 of a kind). A tool an init
  task or `chi.replace_tools` adds later is not in these lines: for a plugin
  with init tasks they say `registered at load:`.

The agent can ask for a switch too, with its `plugin_reload` tool (a
built-in: the full kit declares it, lean reaches it through `find_tools`,
and the child kit removes it; a delegate session has no switch on any kit,
the tool refuses it, so its parent's user switches): `plugin_reload(bundle: NAME)` for the installed
version, `from: PATH` for a folder, `back: true`, `to: HASH` (a version that
ran here) and `out: true` (a test bundle, or a plugin uninstalled since the
session started). Every one of them opens an approval card for you, also
with guardrails off, and only you answer it: not a parent's `chi answer`,
not System 1, not "for the session". It is an accident guard, as every tool
approval is: a shell line that posts `/reload` to a session's HTTP routes
(`/command`, `/turn`, `/ask`) is held only by a pattern rule, the guardrails
bundle's `chi-command-http` ([guardrails.md](guardrails.md)). The card shows the bundle, the hash,
where the bytes came from, the files the manifest lists with their sizes,
what runs now, whether the name has a data folder or stored secrets (names
only), and that the code runs inside chi with your rights and may add
prompt text (a section's text is not shown). Nothing of the
new version runs before your OK: chi reads and keeps the bytes, builds
nothing, and after your tap loads exactly those bytes when the agent's turn
ends (`/reload NAME --to FULLHASH --yes`, from client `switch:NAME`), so a
folder edited after the tap changes nothing. Its answer reaches the agent
as a context note that starts a short turn (session.task_wakes: wake; a
plain note for its next turn otherwise; [sessions.md](sessions.md)). A
Deny leaves the kept bytes, which the agent cannot load (`back`/`to` name
a version that ran here). A Stop of the turn, or a turn that fails, loads
nothing. A participant's turn, a delegate session and a one-turn run have
no switch. One limit: the card's files are the ones the manifest lists; a
file the plugin loads with `require_relative` and the manifest doesn't
list is read when the version is built, after your OK, from the folder as
it is then.

A brand-new bundle, never installed, joins a running session the same way: a
test bundle. `/reload NAME --from PATH` loads its plugin (`NAME@9f3e21aa is
in, a test bundle from PATH`), the forms above work on it, and `/reload NAME
--out` takes it out again; it is gone when the session's worker leaves
([cli.md](cli.md#session-commands)). Beyond the list above:
- Only the plugin's code loads, with hooks, commands, tools, prompt
  sections, toolkits, services, init tasks, tool source, peers, judgments and audiences:
  no fail-closed hook, and nothing else its manifest
  declares (rules, memories, settings, panels, block renderers). It reads
  config.yml's `bundles: NAME:` as the session read it at its start.
- It may not take a name another bundle or chi holds, `/share` and
  `/participants` included, nor the bundle names `core` and `index`.
- `ctx.data_dir` and the secrets go by the bundle's name: a name a bundle
  had before reads what that one left. After `--out` its files stay; a
  thread it started itself can still call `ctx.notify`, `ctx.steer` or
  `ctx.chips`.
- chi web hides the chips of a bundle that is not installed (its writes stay
  in the session's file).

## Trust

A plugin is Ruby code that runs inside chi with your permissions.
**Installing a bundle means trusting it**, as you would a
gem.

- The sha256 is an integrity check, not proof of who wrote the file. A file
  edited after install is not loaded until you reinstall the bundle: the plugin (any of its parts),
  a rule or a script that isn't recorded, is missing or changed is refused in one
  wording, checked in that order (`bundle NAME's plugin/plugin.rb differs from
  the installed one (reinstall the bundle)`), and `chi bundle status NAME` shows
  the plugin `[unrecorded]`, `[missing]` or `[modified]` (a part on its own line under it). A
  `--dev` install skips that check for its own bundle: its files are the
  source directory's, and an edit loads at the next start.
- Install only copies the file (`--dev` links it). The code first runs at the
  next session start.
- The bundle's `manifest.yml` is kept at install and checked the same way: chi
  reads hook events, `context_providers:`, `block_renderers:`, settings and
  `requires_chi` from it only while it has the sha256 recorded at install. An
  edited one isn't read (chi falls back to what the install recorded). `--dev`
  links it, unchecked.
- Guardrail rules keyed by a tool's name apply to plugin tools, as they do to
  chi's own tools; path and command rules see what `targets:` says.

## The bundle commands

- `chi bundle install <dir>`: copies the plugin (and its parts) to
  `<memories>/.bundles/<name>/plugin/`. It records each file's sha256 and
  `requires_chi`, and refuses a plugin or script whose bytes disagree with its
  declared sha256 (`--force` installs it anyway, with the `Checksum mismatch`
  warning; an automatic `chi update` of a shipped bundle only warns). A bundle whose
  `requires_chi` this chi doesn't meet is **refused**: `Install failed: NAME
  can't be installed: it requires chi >= X (this is chi Y)`, exit 1, nothing
  written. `--force` installs it anyway, with the warnings that its plugin,
  hooks and rules won't load. It keeps the bundle's `manifest.yml` beside the record, and
  chi reads the manifest from there at load, so for a bundle installed by this
  chi or later, a key this chi didn't know at install works once a newer chi
  reads it (one installed before reads what its install recorded until
  `chi bundle upgrade <name>`).
- `chi bundle upgrade <name>`: upgrades an installed bundle by name from the
  source its record keeps (its folder, archive or git URL, `#ref` included),
  so a bundle from elsewhere needs no path retyped; `upgrade <source>` takes a
  new one and says `Source changes: old → new`. A dev install is refused: it
  already follows its source.
- `chi bundle status [<name>]`: shows `plugin=plugin.rb` in the list. For
  one bundle it shows `Plugin: plugin.rb [ok|modified|missing]`, a line per part that isn't ok
  (`part client.rb [modified]`) and a `requires_chi` failure.
- `chi bundle diff <name> [plugin.rb | <part>]`: shows your changes and, for a memory file that stays behind, the new
  version's changes and clash headings; `--full` prints the whole texts.
- `chi bundle build --name <name>`: puts the installed plugin (and
  `requires_chi`, its `scripts/` and `context_providers:`) into the built
  bundle.
- `chi bundle run <name> [words…]`: runs the bundle's own command ([A terminal command](#a-terminal-command)).
- `chi bundle uninstall <name>`: removes the plugin with the bundle.
- `chi bundle install --dev <dir>`: links the bundle's plugin, hooks, rules, scripts and `manifest.yml` to `<dir>` instead of
  copying them, with no sha256 check, so an edit applies at the next worker start
  ([cli.md](cli.md#writing-a-bundle-new-test-check)).
- `chi bundle new`, `test` and `check`: start a bundle, run its tests on chi's Ruby, check it as an install takes
  it ([cli.md](cli.md#writing-a-bundle-new-test-check)); `chi bundle try PATH -p TEXT`: run it for one turn in a
  sandbox and trace what it did ([cli.md](cli.md#trying-a-bundle)). The path: [bundle-authoring.md](bundle-authoring.md).
