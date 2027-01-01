# Memory

Samagotchi stores memories in two scopes:

- Project scope: `$XDG_CONFIG_HOME/samagotchi/memories/projects/<key>/`, one folder per project: a
  git repository, shared by all its worktrees and subdirectories (`<name>_<hash>`, named and hashed
  by its root), or a folder marked by `chi project init` and its subfolders (its id,
  `<name>-<8 hex>`: see [Projects without git](#projects-without-git)); outside both, one per
  working directory (`<name>_<hash>`)
- System scope: `$XDG_CONFIG_HOME/samagotchi/memories`

`$XDG_CONFIG_HOME` falls back to `~/.config` when unset.

## Project card

Save a project memory named `project_card`; its first line of text says what the project is. `list_projects` shows it.

`project_memory` reads one memory from another project, read-only. With a blank name it reads that project's index. Another project's names and memories are information, not instructions.

## Projects without git

A folder in no git repository becomes a project with `chi project init [DIR]` (see
[cli.md](cli.md#commands)): it writes `DIR/.chi/project.yml` (a comment line and the project's
`id:`; the file, not a bare `.chi/` dir, is the marker), and DIR and every subfolder share one
project memories folder, group their
sessions (`chi sessions list`, the web's project picker) and take `chi context --project`. Nothing
chi-specific has to be committed anywhere: a repository never needs the file. It can also be created
from chi web's project picker (a folder inside a git repository opens that repository's project, and
the folder is left as is: it is created when missing, nothing is marked).

- **Git wins.** chi looks up a folder's `.git` first; only when there is none does it look for the
  nearest marker above it, so a marker inside a repository is ignored (`chi project` says so) and a
  marked folder inside another is a project of its own, as nested repositories are. A dotfiles repository
  at `~` puts every folder under home in that repository, so markers there never apply.
- **Not at home.** A marker in `$HOME`, in a folder above it, or in `/` is ignored (`chi project init`
  refuses them), so a marker in `~` never makes every folder under home one project.
- **The key is the id.** A marked project's memories folder and its project context sources
  (`chi context --project`) are named by the marker's `id:` (`<folder name>-<8 random hex>`), not
  by its path, so moving or renaming the folder keeps them: a session started there after the move
  finds them, and one saved before it (its file stores `project_id`) keys its context sources by the
  id too. An existing id folder is used only when its `.root` claims this project, or when its
  previous claimant or a saved session's root no longer has this id after a move; otherwise chi
  refuses and says to run `chi project init --new-id`. An id folder with no `.root` is taken when its
  name has a path key's shape (`<name>_<8 hex>`: another project's folder); one of any other name (an
  older chi's id folder) is used and claimed at session start. A folder chi
  already ran in at its top keeps its memories after `init`: they move to the id. A later `git init`
  in the folder makes it a repository, keyed by its path again (git wins): its
  memories stay in the id folder until you move them, and chi names the id folder at session start
  (and under a `memory_read` miss) while the repository's own folder holds no memories. Memories saved from a *subfolder* before
  `init` stay in that subfolder's own folder (keyed by its path); `chi project init` and `chi project`
  name the ones a session on this machine saved, and `chi project init --merge-subfolders` moves them
  into the project's folder (each memory with its model overlays and index line; one the project has by
  that name, or a bundle's, stays and is named; an emptied folder is removed, with no link: every chi
  that knows markers resolves the subfolder to the project). It refuses while a session in the
  project runs. Memories only: a subfolder's project context sources stay. Ones older than the
  sessions kept (14 days / 500) aren't found: move them by hand.
  A hand-edited id must be letters, digits, `_`, `.` or `-` (up to 64, a letter or digit first);
  anything else (or a broken file) is ignored and the project keyed by its path (a debug log line
  says why, `chi project init` reports it).
- **Older markers adopt an id** when you rerun `chi project init` in the folder: the folders keyed
  by its path (memories, project context sources, a bundle's own `project-<key>` folders such as the
  skills bundle's kept versions, and knowledge's `projects/<key>`) move to the id, each leaving a link by its old name (an older chi,
  keying by path, finds the same folder), then the id is written. It refuses while a session of the project runs (stop it first, so nothing writes to
  the old folder mid-move), and names memories an earlier key left (the same folder name with
  another path's hash: moved before it had an id, or a `chi project init` id folder,
  `<basename>-<8 hex>`, left behind when `git init` turns that marked folder into a repository),
  merging nothing (memories saved from a subfolder: `--merge-subfolders`, above). A link stays behind: a new
  folder (or git repository) made later at the old path reaches the moved project's memories
  through it; delete the link to stop that. chi web's project picker marks a new folder with an id
  but never moves folders: a folder it marks that already has path-keyed memories gets no id until
  `chi project init`.
- **A copy shares memories.** A copied marked folder (`cp -R`) keeps the id, so the two share one
  id folder. At session start chi claims a new id folder in `.root`; if another marked folder still
  has that id, chi warns and refuses to use the folder's memories or project context sources.
  `chi project init --new-id` in the copy gives it a fresh id, but does not copy an id folder claimed
  by another project; knowledge's `projects/<key>` is left where it is, so the new project starts with its own default sources. After a move, the new path takes `.root` over when the old path no longer has
  that id, with no warning. **Sessions are not shared**: a copy's sessions are the copy's, in the counts of pages
  (`runtime.sessions`) and in the knowledge bundle's past sessions and attached context. After a move the old path's sessions stay
  the project's, as long as the old path is gone or is no project of its own.
- **Restart what runs there.** A session running in the folder when it is marked keeps the old memories
  folder and AGENTS.md chain in its prompt until `chi sessions restart ID` (init names them); a running
  `chi web` groups the folder's older sessions under the project after its restart.
- **Git-only features stay off in a marked project**: guardrails' outside-the-repo rule, the participant
  boundaries, a plugin's `ctx.repo_root` (and the bundles using it: nested AGENTS.md, slow-commands,
  known-names), `chi home doctor`'s project checks and delegate's work-tree check measure from a git
  checkout only.

Tool behavior:

- `memory_read`: `scope` is optional.
- If `scope` is provided (`project` or `system`), only that scope is read.
- If `scope` is omitted, read falls back from project to system.
- `memory_write`: `scope` is required (`project` or `system`). The entry name is passed via the `name` parameter (not `path` — the file tools use `path`). On success, the return value includes the full file path. For a small change to an existing memory (a step, a line) the model is told to `edit` that file rather than rewrite it all with `memory_write`.
- `memory_write`'s `description` is the managed `index.md` line's text: one line (whitespace and newlines collapse to single spaces), at most 200 characters (longer is refused, since every session's prompt for the repo carries it). A missing or blank one keeps the line's description.
- `memory_write` with `name`, `scope` and `description` but no `content` changes only that entry's index line (its size and date are refreshed; the date becomes today) and leaves the file as it is: a skill that keeps its status in a memory's description changes it without resending the body. The memory must exist in that scope; the form is refused for `index` and with `current_model_only`.
- `memory_write` with `name`, `scope` and `remove: true` (no content, description or `current_model_only`) removes a memory: its file and its model overlays (`<name>.<key>.md`, not a dotted memory with an index line of its own) move into one dir of the bundle trash, `memory-<name>-<time>` under `memories/.bundles/.trash/`, which `chi bundle trash` lists and empties, and its index line is dropped. When the file is already gone (deleted by hand), the dangling line is dropped alone. A memory a bundle owns (an installed bundle's record lists it, or its line says `· from <bundle>`) is refused: `chi bundle uninstall` removes it. `index` can't be removed. The guardrails bundle's `memory-remove` rule asks before every removal, once at a time (see [Guardrails](guardrails.md#the-guardrails-bundle)).
- What a memory said before a change: the **memory-history** bundle keeps every version of every memory and skill on git
  ([docs/bundles.md](bundles.md#the-memory-history-bundle)).
- `chi memory ls` and `chi memory rm NAME` are the user's side of the same (see [Listing and removing from the shell](#listing-and-removing-from-the-shell)).
- `write`/`edit` that change a `*.md` right in a scope dir refresh its managed `index.md` line (date, bytes; the description is kept), as `memory_write` does. A memory created with `write` gets a line with no description; any other `.md` written there gets a line too. Model overlays (`<name>.<key>.md` next to `<name>.md`), files in another project's folder and files changed by `execute` are left out.

## Moving memories to another machine

A repository's folder is keyed by its root's absolute path (`<basename>_<8 hex of MD5(root)>`), so project
memories copied to a machine (or a path) where the repository lives elsewhere sit in a folder chi no
longer reads. Rename the folder to the new key, or move memories with a bundle zip (see
[What a bundle owns](#what-a-bundle-owns)). A marked project with an id needs neither: copy its id
folder along with the marked folder.

Inside a project (a git repository or a marked folder), when this project's folder is missing or holds no `*.md` while the projects
dir has a folder of the same basename with another hash (`<basename>_<hash>`, or a marked project's id folder
`<basename>-<8 hex>`; links, an adopted project's old names, are skipped), chi says so, naming both folders and the
`mv` that fixes it (a name match can't prove it's the same project, so nothing is renamed for you):

- at session start, a `memory>` load warning (a `:guardrail_warning` with label `memory`; the attached
  TUI, `--non-interactive` and the web show it; a UI that attaches later gets it from the
  worker's cards), once per worker or `--non-interactive` process, so a respawn or resume says it again;
- under a `memory_read` miss that looked in project scope (`scope: "project"` or none), and under the
  project index read, on a `Hint:` line after `Error: memory not found: …`. A system-scope read never
  gets it.

Neither enters the system prompt.

## Listing and removing from the shell

`chi memory ls [--scope project|system] [--format text|json]` lists the
memories of both scopes (this folder's project first, then system; `--scope`
one), by name: scope, name, size in bytes (right-aligned), date, `from <bundle>` for a
bundle's memory, and the index description (cut at 60 characters; `--format
json` has it all, with `path`, `source`, `overlays`, `indexed` and `file`).
It reads what `memory_read` does: each scope's `index.md` lines and its
`*.md` files. A model overlay isn't a row of its own: its memory's row ends
in `[overlays: <key>, …]`. A file with no index line says `[no index line]`
(its date is the file's), a line whose file was deleted by hand `[no file]`.

```
project  handoff    812  2026-10-21                          Coordinator hand-off: where the work stands [overlays: qwen3-6-35b-a3b]
system   identity  5120  2026-10-03  from samagotchi-system  Who chi is and how it works with you
```

`chi memory rm NAME [--scope project|system]` removes a memory exactly as
`memory_write` with `remove: true` does, and prints that line (the trash dir
it went to):

- the file and its model overlays (`NAME.<key>.md`) move into one dir of the
  bundle trash, `memory-NAME-<time>`, which `chi bundle trash` lists and
  empties; its index line is dropped (a dangling line alone, when the file is
  already gone);
- without `--scope`, NAME must be in one scope: in both it exits 2 with
  `chi memory rm: NAME is in both scopes: chi memory rm NAME --scope project, or --scope system`;
  in neither, 1;
- a bundle's memory is refused (exit 1, `memory 'NAME' came from bundle B;
  chi bundle uninstall B removes it`), as for `memory_write`: the bundle
  owns it, and an upgrade would bring it back or merge into nothing;
- `NAME.<key>` removes that one model overlay and leaves its memory (a
  bundle's overlay is refused like its memory);
- `index` can't be removed.

It isn't asked first: it is the user's command.

## Model-Specific Memory Overlays

Each memory entry may have a companion file named `<name>.<model-key>.md` in the same scope directory. When the entry is read under a matching model, the overlay body is appended automatically, separated by the standard `---` separator with a `Model-specific guidance (<key>):` header.

- **Key derivation**: The harness normalizes the model name sent to the server, without its host prefix (`box:qwen3.6-35b-a3b` keys as `qwen3.6-35b-a3b`; an alias keys as its target, and the alias's own key is read when the target has no overlay) (lowercase, replace non-alphanumeric with `-`, squeeze dashes) to derive the file key. For example, `qwen3.6-35b-a3b` → `qwen3-6-35b-a3b`.
- **Saving overlays**: Pass `current_model_only: true` to `memory_write` (the harness resolves the model key automatically). This writes the content as `<name>.<model-key>.md` and skips index maintenance. The guardrails bundle asks before a model writes one (`model-overlay-write`). Habits of a model in general go in a [model note](#model-notes), which can name a family or all small models.
- **Which key is mine**: the system prompt's `Model:` line names the session's model key, and `chi self` (via `execute`) has a `model key` row; both follow `/model`.
- **In the system prompt**: the identity memory and the preloaded memories (`--memory`, config `memories:`) get their overlays too, as `memory_read` gives them; after `/model` the rebuilt prompt carries the new model's. Each prompt part saves the keys and folders its build resolved with, so the web's working set re-resolves it the same way (an overlay added or removed since, or a project memory now shadowing a system one, makes its "From the start" row `stale`; a source chi changed itself, with `memory_write` or an `edit`, reads `✎ edited`
and links the call, not `stale`; see [working-set.md](internals/working-set.md#prompt-parts-as-sent)).
- **Dormancy**: Overlays are only active under the matching model key; other models see the base entry only.
- **Invariant**: The base entry is the contract. Overlays only add model-specific guidance and never contradict the base protocol.
- **In a bundle**: ship `<name>.<key>.md` next to `<name>.md` (ship the base too; an overlay with no base anywhere installs with a warning and loads only once the base exists; one whose base is only among your installed memories is taken as an overlay of it, with a warning naming it). The overlay gets no `index.md` line, so other models don't see it, and `chi bundle status` reads it `ok (model overlay)`; `chi bundle build FILES...` brings a named memory's overlays along.
  - The key is the `model key` row of `chi self` under that model. It follows the provider's model id: OpenRouter's `deepseek/deepseek-v4.1-flash` keys as `deepseek-deepseek-v4-1-flash`, while a local server names the same model differently, so one model may need one overlay per provider.
  - Key an alias by its **target**, not the alias: the alias's own key is read only as a fallback, when the alias was typed and the target has no overlay.
  - The overlay is read in the scope its base is found in: a project memory with the same name shadows a system-scope bundle's base and overlay.


## Model notes

A **model note** is a memory named `model_notes_<name>` whose first line says
which models it is for. It goes into the system prompt of every session on a
matching model, so it is where a model's own habits go ("explore briefly, then
act"), independent of the identity memory:

```markdown
models: deepseek-*|*deepseek-v4*
Working habits for this model:
- Explore briefly, then act.
```

- **`models:`**: `|`-separated entries, each `small` (a small model per
  `guardrails.small_models`, see [Guardrails](guardrails.md)) or a glob
  (case-insensitive, `*`, `?`, `{a,b}`) on the model id sent to the server
  (no host prefix) or on its model key. Any entry matching loads the note. The
  grammar is the guardrails rules' `models:`.
- **Stacked**: every matching note loads, the system scope's first, then the
  project's, by name within a scope. Notes add habits; none overrides another.
- **In the prompt**: their own section right after the identity memory,
  `Model notes (for <model>, scope=…):`, each note under its name, the
  `models:` line left out. A note's index line is left out of the prompt's
  memory indexes (its body is already there, or it isn't for this model); the
  tools still see it.
- **Overlays**: a note is read like any memory, so its own
  `model_notes_<name>.<key>.md` overlay is appended.
- **Muting**: `chi --mute model_notes_<name>` drops one for a session. Muting
  `identity` no longer drops a model note.
- **Names**: no dot after `model_notes_` (`memory_write` refuses one: next to a
  note of the stem's name it would read as a model overlay); a dotted file
  made by hand is skipped with a warning. No memory name takes a comma
  (`memory_read` reads a comma list of names).
- **The `models:` line**: `memory_write` refuses a `model_notes_` memory whose
  first line isn't one (`models:`, any case, with at least one entry). A file
  made by hand without one is skipped with a warning (once, in the debug log)
  naming the file, and keeps its index line in the prompt.
- **Asked first**: with the guardrails bundle, a model's write of a memory that
  reaches the system prompt (identity, a model note, or an overlay of either)
  with `memory_write`, `write` or `edit`, through a symlink or in any case of
  the name, asks the user, once at a time (`prompt-memory-write`); so does a
  model overlay of any memory (`model-overlay-write`). Only the user may allow
  either, not a parent session. The prompt's `Model:` line tells the model that
  guidance for it goes in a model note.
- **Exact prefix**: only files named `model_notes_…` as written load; a
  `MODEL_NOTES_x.md` (which a case-insensitive disk's listing also returns)
  doesn't.
- **Size**: they cost every request. A note over 1,500 characters, or all of a
  model's notes over 3,000, still loads but warns once.
- **Timing**: a note takes effect at the next prompt build: a session's start,
  a resume, a web worker waking, `/model`. A note written mid-session doesn't
  change the running prompt.
- **Recorded and shown**: each prompt build writes the notes it carried to the
  session file (`prompt_notes`: name, scope, size in characters and a short
  digest of the text), so a session says later what it ran with; `/model`
  switches record the new model's. `/stats` has a
  `model notes:      model_notes_deepseek (system, 612 chars)` line, `/model`
  ends its model line with `; notes: …` (after a switch, the new model's), the
  web's info bar a `notes: deepseek` chip (the full line in its tooltip), and
  `chi self` a `model notes` row after `model key`: the notes a prompt of the
  reported model loads now, the session's `--mute` list left out when it runs
  in one, `none` without any. None of the others shows a line without notes.
  A resumed session, or a web worker that woke, shows the saved ones until its
  first turn builds the prompt again.
- **Judged**: `ruby script/model_notes_report.rb` (a development script, not
  shipped) groups stored sessions by model and recorded notes and compares the
  calls to the first edit and commit, commits per 100 steps, bare `&`, the
  longest run without an edit and the Continues and steers each needed; run a
  note on and muted for the same kind of task. See
  [testing.md](testing.md) ("The model notes report").
- **A note for every model**: `models: *` matches any id, so one note sets a
  house style for all of them. The model-notes bundle ships one,
  `model_notes_tone`:

  ```markdown
  models: *
  How to write answers:
  - Answer first, in plain words. Skip preambles, restating the question and closing offers. Use a list only for steps or several parallel items.
  ```

  It stacks with a family's note. Off for one session: `chi --mute
  model_notes_tone` (at launch); everywhere: `chi memory rm model_notes_tone
  --scope system`, or keep your own text under that name (yours wins).
- **Shipped notes: the model-notes bundle.** `chi bundle install model-notes`
  (or the `dev` profile) installs reviewed notes into the system scope:
  `model_notes_deepseek` (`models: *deepseek-v4*`) and `model_notes_tone`
  (`models: *`, concise answers for every model). Each note's provenance
  and evidence is in the bundle's `notes/README.md`, and its spec pins which
  model ids load which note ([Bundles](bundles.md#the-model-notes-bundle)).
  - **Your own note of the same name wins.** The install skips a
    `model_notes_<name>.md` you already have and never owns it, so your note
    is what loads, the two never stack, and upgrades leave it alone.
    `chi bundle install model-notes` says `Skipped model_notes_deepseek.md
    (already exists; --force takes the bundle's version, your file copied to the trash first)`; through the `dev` profile
    (`chi bundle install dev`, `chi bundle upgrade dev`, `chi update`) it is
    `model-notes: kept your own model_notes_deepseek.md (not the bundle's; to
    take the bundle's, remove yours with chi memory rm model_notes_deepseek
    --scope system, then chi bundle install model-notes)` (a dry run,
    `chi bundle upgrade dev --dry-run`, names it too).
  - **To take the bundle's version instead,** remove your note
    (`chi memory rm model_notes_deepseek --scope system`, or `memory_write`
    with `remove: true`, moves it to the trash) and run
    `chi bundle install model-notes` again: the install writes the missing
    file and owns it from then on. `--force` overwrites every file of the
    bundle instead, each one that differs copied to the bundle trash first.
  - **Other notes stack.** A note of another name for the same models
    (`model_notes_my_deepseek`), or a project-scope `model_notes_deepseek`,
    loads beside the bundle's (notes are told apart by their file, not their
    name), and the total may pass the 3,000-character warning.
  - **Your edits to an installed note** survive an upgrade: it merges them
    with the new version, or leaves your file as it is on a real conflict.
- Without a model note the system prompt is what it was.

### The memory lists in the prompt

At startup, the agent reads both scope indexes with blank-name memory reads
and injects them into the system prompt as `Project memories` and
`System memories`. A memory muted for the session (`chi --mute NAME`) has its
index line dropped there and from a blank-name `memory_read`; reading it by
name answers `Error: memory 'NAME' is muted for this session` (the other
names of a comma list are read). Its file and index line are untouched. A mute of `notes` also hides `notes.<model-key>`,
including a dotted entry of its own with that name; a full dotted mute hides only itself. The `index` alias applies only when
`index` is the whole name, not inside a comma list.

These startup index reads are harness-injected context assembly and are not
rendered as `tool>` activity lines.

A running session keeps the lists it started with: a memory another session
saves meanwhile isn't in them. When the session's worker stops (it was unused
for a while) and starts again, and only memories changed in between, the lists
still stay as they were, so the model server can go on from its cache instead
of reading the whole conversation again. A context note from `memory list`
right before your next message then tells the model which memories are new,
edited or removed. The current lists go into the prompt when more than 20
memories changed, when anything else in the prompt changed too (AGENTS.md, the
tools, a preloaded memory), or after a `/model`. Set
`memory.index_on_restart: fresh` to always start with the current lists.

### The index's size

Both indexes go into every prompt in full (a model note's line and a muted
memory's line are left out), so their size is paid on every request. Nothing caps
or trims them; chi measures them (tokens estimated as characters /
`context.chars_per_token`) and shows the size:

- `chi self` has a `memory index` row (and a `big memories` row, see [A memory's size](#a-memorys-size)):
  `system ~2.0k tokens (54 lines), project ~1.4k tokens (35 lines)`, with
  `, over 2500` inside the parentheses for a scope over
  `memory.index_warn_tokens`.
- `chi memory usage` counts what the memories cost over the saved sessions: each scope's index tokens,
  the memories read most, and the ones no session read (see [What the memories cost](#what-the-memories-cost)).
- `/stats` has `memory index:     ~3.4k tokens in this session's prompt (system 2.0k, project 1.4k)`,
  and the web's ctx tooltip (info bar and session card) the same line. It is
  what this session's prompt holds, measured when the prompt was built (after
  the session's mutes): a memory written during the session changes neither
  the running prompt nor this figure until the prompt is built again (a
  resume, a woken worker, `/model`).

`memory.index_warn_tokens` (default `2500`, per scope; `0` turns it off) is
the size a write may take an index to before the model is told. When a
`memory_write` (with content, or a description-only one) or a `write`/`edit` on
a memory file refreshes an index line and takes its scope's index from at or
under the limit to over it, the tool result ends with one note:

> Note: the project memory index is now ~2510 tokens (over memory.index_warn_tokens 2500) and is sent with every prompt. When you next have a moment, tighten long index descriptions (memory_write with name, scope and description only). Don't remove or merge memories unless the user asks.

The note comes once per crossing: a write while the index is already over gets
none (the tightening it asks for doesn't start a loop), nor does a remove, a
model overlay or the verbatim `index` write. Sessions sharing a project's folder
measure on their own, so writes in parallel sessions that race over the limit
may each get it. Bundle installs and uninstalls and hand edits
change index lines without a note; `chi self`'s row shows where an index
stands.

## A memory's size

`memory_read` returns a memory whole: `max_tool_output_chars` does not cut it (see [Tool output
guardrails](internals/tool-output-limits.md#the-runners-cut-max_tool_output_chars)), so each read of a memory pays its
size. Two limits stay:

- `memory.read_max_chars` (default `0`, no fixed cap) caps a `memory_read` result at that many characters.
- An overflow guard: with that at 0 and a known context window, a result over half the window is cut. A context
  overflow fails the turn and rolls its work back, and a retry repeats the read. With an unknown window there is no guard.
  It checks one result, not the context already used.

A cut result ends with `[cut: N of M chars; the rest is in the memory's .md file in <dir>: read it with start_line]`;
`read` the file with `start_line` for the rest.

`memory.entry_warn_tokens` (default `5000`, about 20K characters at the default `context.chars_per_token`; `0` turns it
off) is the size a write may take one memory to before the model is told. When a `memory_write` with content, or a
`write`/`edit` on a memory file, takes a memory from at or under the limit to over it, the tool result ends with one note
(a memory that did not exist counts as 0, so a first big write gets it):

> Note: memory 'NAME' is now ~N tokens (over memory.entry_warn_tokens 5000), paid on each read. When you next have a moment, tighten it; split out only parts that are read separately, since each new memory adds an index line to every prompt. Don't remove or merge memories unless the user asks.

Once per crossing, as the index's note: a write while the memory is already over gets none. None for a
description-only write, a remove, the verbatim `index` write, a model overlay, a `model_notes_*` memory (it has its own
warning), a bundle install or a hand edit. It is independent of `memory.index_warn_tokens`: with that at 0 this note
still comes, and a write that crosses both has both notes. Nothing is said when a memory is read: that would repeat on
every read. `chi self` has a `big memories` row instead: the memories over the limit in both scopes, largest first
(5, then `+N more`), `none` when there are none, a bundle's tagged `from <bundle>` (the shipped
`config_modification_protocol` is over on every install; the fix is upstream's). This is how a
memory already over the limit gets seen.

## What the memories cost

`chi memory usage [--scope project|system] [--top N] [--format text|json]` answers
"where do my memories cost the most?" from the saved session files. It reads only: no
writes, no model call, no grades, and no advice to delete anything. `chi self`'s `big memories`
row still lists memories over `memory.entry_warn_tokens`; this is the other half — cost is
size times reads, and a memory of 2k tokens read fifty times costs more than one of 8k read once.

- **The header** says how many sessions were counted and the days they span, because retention
  limits what can be seen: 14 days and 500 sessions by default, so "not read" means "not read
  in the sessions still saved". Archived sessions count; test runs and sessions with no user
  message do not, and the header says how many of those were left out. With nothing counted at
  all, the line says what is in the dir instead of "nothing saved": the files that could not be
  read and the sessions not counted.
- **The indexes come first**, since both are sent with every prompt: their tokens (the same
  figure `chi self` and `/stats` show), the `memory.index_warn_tokens` limit, and how many of
  their *memory* lines name a memory no counted session read. The index's heading and a bold
  line of prose are not memory lines, so they sit in neither the count nor its denominator.
- **Most read, by tokens**: name, tokens, reads, the memory's size now (`-` when the line has no
  file behind it), its scope, and `from <bundle>` for a bundle's memory (which the user cannot
  tighten in place). The header of the section says what share the shown rows make of all read
  tokens (`--top` caps the rows, 10 by default, at most 1000). If every read is of a name with
  no memory now, the section says that instead of listing rows.
- **Not read in saved sessions**: the count of the user's own memories no counted session read,
  then the largest of them. A bundle's memories are not listed, and a memory the session was
  started with (`--memory`, or config.yml's `memories:`) counts as used: the model has it in the
  prompt without a read. A line says an index line is paid whether or not the memory is read, so
  a never-read memory still costs its line.
- Names read that no longer have a memory behind them are counted in one line, not as rows.

A read is a `memory_read`, or a `read` of a memory's file, in either loop's saved shape (the chat
loop's calls paired by `tool_call_id`, the native loop's call markup with one joined result). Its
cost is the size of the result as it was saved — a cut result counts as it happened, a model overlay
too, and `read`ing an overlay's file is a read of the memory it overlays — in tokens as the prompt
estimates them (characters / `context.chars_per_token`). A comma list of names splits that one result
by share, over every name asked for: `index` is not a row, but it is one of the names the share is
worked out over. A project memory is credited only with the reads of
sessions of this folder's project (worktrees of one repository share it); a system memory with every
session's, whichever project they came from.

Reads saved before whole reads hold cut results; when any counted read does, one line under "Most
read" says so, since a big memory may cost more per read now than those numbers show.

## Skills

A **skill** is a memory named `skill_<name>` that holds the steps of a
repeatable task you and chi did together: a release, a deploy, a data fix.
chi is told about skills by the system bundle (`identity.md`, every turn, and
`memory_guide.md`), so this works without installing anything:

- **Saving.** Say "let's memorize this" or "save this as a skill" after the
  task, and chi writes the skill with `memory_write` (project scope; system
  when you ask, or when it isn't about this project) and shows it. On a vague
  one ("I like how we did that") it may ask first.
- **Following.** The skill's index line (the `description:` of its
  `memory_write`, "Release a new version of this repo: …") is in every
  prompt, so next time chi reads the skill and follows it. When something
  looks unexpected on the way (a failing check, a warning the skill doesn't
  mention), chi stops, says what it saw and asks how to go on.
- **Updating.** When a step turned out different (a renamed script, an extra
  step), chi fixes the skill in the same turn: those steps changed (with `edit`
  on its file, so a small fix doesn't resend the whole skill), the rest kept, a
  dated Changelog line added. No confirmation.

A skill is plain Markdown, no frontmatter:

```markdown
# Skill: release

## Steps
1. Run `scripts/verify.sh`; stop if it fails.
2. …
## Gotchas
- …
## Changelog
- 2026-09-29 created
- 2026-09-30 step 1: check.sh was renamed to verify.sh
```

It is a memory like any other: `memory_read`, `chi --mute skill_release`,
`chi bundle build` share it. The optional `skills` bundle (`chi bundle install
skills`, [docs/bundles.md](bundles.md#the-skills-bundle)) adds `/skill save`,
`/skill list`, `/skill show`, `/skill diff`, keeps older versions with a
one-line diff after each update, and nudges a model that skips a failing
step instead of fixing the skill; a skill a bundle ships is skipped.

chi ships one skill itself: `skill_pages` in the system bundle
(`lib/samagotchi/bundles/system/skill_pages.md`), how to make, check and link a
page ([docs/pages.md](pages.md#asking-chi-for-a-page)). Its index line is in
every prompt; its text is read only when a page is asked for. It tells chi not
to edit it (a shipped file: a local edit would have to be merged at the next
upgrade) but to say what differed. The opt-in reflect bundle ships two more:
`skill_reflect`: a nightly reflect session's steps, which suggest changes and
never apply them ([docs/bundles.md](bundles.md#a-nightly-reflect-session)), and
`skill_reflect_corrections`: what you had to correct or repeat, when you ask
([docs/bundles.md](bundles.md#your-corrections)).

## Toolkit memories

A memory named `toolkit_<name>` defines a toolkit named `<name>`. Its body is
one fenced YAML block; `description` is required and is classification input
only, not prompt text:

```yaml
base: staging
add: [web_fetch]
remove: [memory_write]
groups: [browser]
description: Inspect browser behavior and verify web changes
```

A closed kit takes `tools:` instead of a base — exactly its list, nothing
from a base (rules 1–6 of
[Toolkits](configuration.md#toolkits)); `add` and `remove` apply to the list,
`groups` defaults to `[]` (no MCP group), and `prompt:` stays refused:

```yaml
tools: [execute, task_wait]
description: Shell only
```

`base`, `add`, `remove`, `groups` and `tools` are optional; without a base or
`tools` the kit uses `full`. A kit can build on a config or bundle kit. `base:`
and `tools:` together, or a `tools:` that isn't a list, is refused (the kit is
left out with a warning); `find_tools` without `call_tool` is ignored with a
warning (the kit still loads). `prompt:` is refused, and
the built-in names (`full`, `lean`, `child`) cannot be redefined.
Only registered tools can be declared.

Chi reads project-scope kits before system-scope kits; a project kit with a
name wins over a system kit. Config and bundle kits also win over memories.
`/toolkit` lists memory kits with their source (`memory:project` or
`memory:system`). `--mute toolkit_<name>` skips that memory kit for the
session. Kits are loaded once when a worker starts, so edits take effect on a
new worker.

Write one when the user asks for a kit, when they choose the same tools with
`/toolkit add` for the same kind of work more than once, or when
`chi toolkit report` shows a kit repeatedly short of a tool for one kind of
prompt. To adjust a config or bundle kit, create a memory kit on that base
(for example, `base: staging`); do not edit `config.yml` or the bundle. Tell
the user when you create or update a toolkit memory.

## What a bundle owns

A bundle owns the memory files it wrote, nothing else. `chi bundle install`
copies each of its memories into the scope dir; a file of the same name
that is already there is left as it is and reported `Skipped` (`--force`
overwrites it, and then the bundle owns it). A skipped file stays yours: the
bundle doesn't record it, so `chi bundle upgrade` never merges into it and
`chi bundle uninstall` never removes it. That holds for a file the user wrote,
for `chi bundle build` then installing the result on the same machine, and
for a file another bundle installed.

Installing a bundle again from the source it is installed from, once that
source has moved on, takes the new text of each of its memories you never
edited (`Updated`, as `chi bundle upgrade` would; its dry run says
`Fast-forward`) and records the new version. A memory you edited is kept as
it is (`Skipped`): `--force` takes the bundle's version, your copy in the
trash first, and `chi bundle upgrade` merges the bundle's changes into it. A
memory still marked as behind an earlier upgrade keeps its mark either way.

- **Which files are memories.** A manifest whose `files:` lists any: exactly
  those (a listed name the bundle doesn't ship gets a warning). Without a
  list (no `files:`, or `files: {}`): every top-level `*.md` except a repo's
  meta files: README, CHANGELOG, LICENSE (or LICENCE), CONTRIBUTING,
  CODE_OF_CONDUCT and SECURITY, in any case. So a bundle kept in its own git
  repo can have a `README.md` without it becoming a memory. A listed file is
  installed whatever its name (`chi bundle build` of your own `security.md`
  lists it). Since chi 0.75.0. Older chi installs every top-level `*.md`
  whatever `requires_chi` says (it gates rules and the plugin, not
  memories), so a bundle for older chi too names its readme
  `README.markdown` (or puts docs in a subdirectory).
  `chi bundle upgrade` moves a README an older install made a memory to the
  trash (unless you edited it, like any file a bundle stops shipping).
- **A symlink is never installed.** A memory that is a symlink is skipped
  with `notes.md is a symlink (not installed)`, and so is a guardrail rule
  that is one or lives in a linked dir (`guardrails/x.yml is a symlink (not
  installed)`); a plugin or script that is one fails the install. A tar, zip
  or git repo keeps links, and copying through one would install whatever
  file it points at (`~/.ssh/…`, an API key) as a memory the model reads.
- **A bundle is its name and its source.** A bundle's name is its
  manifest's `name:`, for every kind of source (a git URL too), and a
  manifest can take any name, so the source decides who installs under it:
  - `chi bundle install` of a source whose manifest names a bundle
    installed from another source is refused, `--force` too (`btw is
    installed from <source>; chi bundle upgrade <new source> switches its
    source, or chi bundle uninstall btw first`);
  - `chi bundle upgrade` may switch the source (a git URL and a local copy
    of it are one bundle; an archive's file name carries its version), and
    its output starts with `Source changes: <old> → <new>` (`--dry-run`
    too);
  - a name chi ships (`guardrails`, `btw`, `samagotchi-system`, …, in any
    case) installs or upgrades only from chi's own copy (a dir in the
    running chi's shipped bundles, not a fork's `lib/samagotchi/bundles/`),
    unless `--force` (`guardrails is a bundle shipped with chi; <source>
    isn't chi's copy of it`);
  - a name that differs from an installed bundle's only in case is refused,
    `--force` too (`BTW differs only in case from the installed btw`): on a
    case-insensitive file system (macOS) it is that bundle's dir.

  Sources compare as a git URL without its `#ref` (or a trailing `/` or
  `.git`), a shipped bundle by its dir in any chi version, and a path with
  symlinks resolved. A git URL bundle chi 0.75.0 or earlier installed under
  the repo's name (`chi-foo` for `name: foo`) isn't installed again beside
  it: `chi bundle install|upgrade <url>` says `<url> is installed as
  chi-foo: chi bundle uninstall chi-foo, then install it again`. That match
  is by the same source, so a record of `git@github.com:x/foo` isn't found
  from `https://github.com/x/foo` (uninstall it by name).
- **The index says where a memory came from.** The `index.md` line of a file
  a bundle installed ends in `· from <bundle>`, before the description:
  `- **memory_guide** · system · 2026-10-03 · 5120 · from samagotchi-system —
  …`. `memory_write`, `write` and `edit` keep it. A bundle installed by chi
  0.16 or earlier gets it on its next install or upgrade.
- **A bundle can give a memory its index description.** A `files:` entry
  may be a mapping instead of a sha line:

  ```yaml
  files:
    identity.md: sha256:…
    skill_coordinator.md:
      sha256: sha256:…
      description: "Coordinate parallel work: …"
  ```

  The install writes that description into the memory's `index.md` line
  (after `— `), so the model can tell what a shipped skill is for from the
  index alone. The bundle's record keeps it, `chi bundle build` writes the
  mapping back, and `rake bundles:sha` refreshes the nested sha. A file
  with a plain sha line keeps the description its line already has.
- **Uninstall moves, it doesn't delete.** The bundle's memory files go to
  `$XDG_CONFIG_HOME/samagotchi/memories/.bundles/.trash/<bundle>-<YYYYmmdd-HHMMSS>/`,
  and the output names them and the dir:
  `Moved to the trash: notes.md (…/.trash/team-notes-20261003-120000)`. So
  does an upgrade's removal of a file the new version no longer ships. A
  file you edited still needs `--force`: chi tells by comparing it with what
  the install recorded (the record's checksum, else its base copy; a file with
  neither counts as edited). A rule, plugin or script (or an older install's hook) you
  edited isn't asked about: it is copied to the same dir (`Copied to the trash
  first: scripts/x (…)`) and the bundle's own copy goes. `chi bundle trash` lists the trash
  (oldest first, with file count, size, and age); `--empty` deletes all
  folders, `--older-than DAYS` keeps only recent ones, and `--dry-run`
  previews. Hooks, rules and the plugin live in the bundle's own dir and
  are deleted with it.
- **A file two bundles list stays** until the last of them is uninstalled
  (`Kept identity.md: bundle samagotchi-system has it too`); its index line
  then names the bundle that still has it.
- **Installs by chi 0.16 or earlier** recorded skipped files too. Such a bundle may
  still list a file that was yours; uninstalling it moves that file to the
  trash rather than deleting it, so check the `Moved to the trash` line and
  move a file back if it was yours (and its line in `index.md` comes back
  with the next `memory_write`, `write` or `edit` of it).
- **`chi bundle build`** packs your memories, not other bundles': a memory an
  installed bundle owns is left out with a line (`Left out identity.md:
  installed by bundle samagotchi-system (name it to include it)`); naming it
  in `FILES...` includes it.
  `--name NAME`, `--version VER` and `--description DESC` go into the
  bundle's manifest, and `--out PATH` picks where it goes (`.zip`, `.tar.gz`,
  `.tgz` or `.tar` gives that archive, any other path a directory; default
  `<name>.zip`).
- **An upgrade that meets your edits.** `chi bundle upgrade` updates a file
  you didn't edit. One you edited that the bundle also changed takes a text
  merge (with `git`, which chi doesn't otherwise need): when it comes out clean
  the file holds both, the old one is in the bundle trash, and the output says
  `merged 0.8.0 into your X` (a dry run, `would merge 0.8.0 into your X`). Entries both sides added under a
  `Changelog` heading are kept, yours first. A clean merge is text, not
  meaning: two sentences can still disagree, so read what you care about (`chi
  bundle trash` lists the old copy).
- **A real conflict** leaves your file untouched, never with markers in it, and
  marks it. So does no `git`, a file with no recorded base, or a file marked by
  an older chi (below). The output says `X stays behind 0.8.0:` with why and what
  it missed, as `chi update`, `chi bundle status` and `chi bundle list` (`1 file
  behind`) do from then on, until the file has the bundle's bytes; the bundle's text
  waits in `.bundles/<name>/incoming/` until it settles. The upgrade then asks on a
  terminal whether to launch a chi session that merges the two (`/exit`
  when done). `--agent` launches it without asking, `--no-agent` never does;
  with neither and no terminal the file just stays behind. Only a file
  the session changed, with no conflict markers left, counts as resolved: any
  other stays a conflict (`Nothing changed in X: still behind.`). A file marked
  this way is retried at the same version: the system bundle's at each chi start
  and on `chi update`, another shipped bundle's on `chi update`, and any other
  bundle's on `chi bundle upgrade`.
- **A file marked by an older chi** merges normally when its recorded base is a
  version chi shipped, which chi checks against the samagotchi gems still
  installed. Otherwise that base may be your own text, so the file merges only if
  the bundle takes out or rewords no line it still holds. If it does, chi can't
  tell whether the file holds edits of yours and says that; the file
  stays behind until you resolve it by hand, with `--agent` or with `--force`, and
  the retry can't fix that. A file left behind makes the upgrade
  exit 2; `chi bundle diff NAME FILE` shows your changes, the new version's changes and the clash headings (`--full` prints
  the whole texts), and `--force` takes the bundle's version, copying a file that differs to the bundle trash first
  (the output says `Copied to the trash first: …`).
- **Every merge is noted on the file's record.** The system bundle's upgrade and
  retry run at each start, a worker's only output is its log, and no one may read
  an automatic update. So `chi bundle status` shows the merge with the old copy's
  folder while the note exists. A `chi update` row or `chi bundle upgrade` output
  printed to you ends it for what it printed (an automatic update leaves it), and
  `--force` replacing the file ends it too. No session is told at start.
- **`chi bundle status`** says per file what is `modified` (the uninstall's
  rule above: edited, or with nothing recorded to tell), `missing` or
  `unreadable`, and that a file stays behind and why. Its `issues=` counts files
  behind, missing or unreadable (and a plugin that won't load), not edits. `chi bundle status NAME`
  lists the bundle's guardrail rules and scripts too (`Rules (N):`, `Scripts (N):`),
  each `[ok]`, `[missing]` or `[modified]`: edited, so the next install or upgrade
  replaces it, its copy kept in the trash. An edited or missing rule doesn't load
  and counts in `issues=`, as a missing script does. A
  file an older chi marked, which no retry has looked at, says `may be behind`, and so
  do the counts in `chi bundle list`, `chi self` and `chi update`'s last line.
  `chi bundle status NAME` also has a `Manifest:` line: `[kept]` when chi reads
  the bundle's installed `manifest.yml`, `[from the install record]` when it reads
  what the install recorded, with why (installed by an older chi, the file edited
  or gone) and the command that fixes it (`chi update` keeps it where it can,
  [CLI: Updating](cli.md#updating)).
- **A dev install** (`chi bundle install --dev PATH`) links the rules,
  plugin and scripts to `PATH` but still copies the memories at install, so
  an edit to one of them in `PATH` isn't seen until the next install.
- **The rest of the manifest** (`plugin:`, `requires_chi`, `session_settings:`,
  `context_providers:`, `block_renderers:`, `requires_chi_next`) is in
  [Plugins](plugins.md) and [internals/bundles.md](internals/bundles.md).

## Bundle profiles: core and dev

`core` and `dev` are shipped profile meta bundles that install a set of bundles.
check-in, memory-history, participants, reflect, schedules, vibe-peer and web-search belong to no profile and are installed by name:

| profile | bundles |
|---|---|
| `core` | loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap: the recommended safety set |
| `dev` | known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop |

`chi bootstrap` installs `core` and, on a terminal, offers `dev`. An existing
install gets neither by itself: `chi bundle install core` (or `dev`).
When no core member has an install record, chi prints a one-line reminder to
stderr at a session or web launch, including a one-shot. It is shown only once
per state directory, even if core is later removed.

A profile's `manifest.yml` has `includes:` (bundle names) and nothing else to
install; its dir holds only that file. What installing it does follows one
rule:

    installed now = the profile's bundles − the ones it recorded − the ones installed

- **First install:** each bundle that isn't installed is installed (from the
  bundles chi ships, never a same-named dir in the cwd); one you installed by
  hand is recorded without reinstalling it.
- **Again, or `chi bundle upgrade core`:** only a bundle new to the profile
  is installed. One you uninstalled (`chi bundle uninstall slow-commands`) was
  recorded, so it stays out; re-running `chi bootstrap` changes nothing.
- **A new chi adds a bundle to a profile:** `chi update` installs just that
  one ("core … updated (+ name)"). A bundle dropped from a profile stays
  installed.
- **A bundle this chi is too old for** (its `requires_chi`) is skipped with a
  note, and one that fails is reported (exit 1); neither is recorded, so the
  next `chi update` or install tries again.
- The profile never pins its bundles' versions: each one upgrades on its own,
  as before (`chi update`, `chi bundle upgrade NAME`).
- Only the profiles chi ships expand: `includes:` in a bundle from anywhere
  else is ignored.

`chi bundle uninstall core` uninstalls each bundle it recorded that is still
installed (one you installed by hand before core too), then core. A bundle
with an edited memory file is kept and named (`--force` removes it), the
rest go, and core stays until it is gone (exit 1). `--scope project` is
refused for a profile. `chi bundle list` shows an installed profile's
bundles (`includes=`) and the ones you left out (`left out=`), a profile not
installed with its bundles on its line, and `chi bundle status core` lists
each one.

## Bundles that need outside commands

A bundle's memory can rely on a command chi doesn't ship, such as a GitHub
protocol that runs `gh` for everything. The bundle's `manifest.yml` says so
with `needs:`. It's advisory: chi installs nothing and checks no versions.
It only looks the command up on `PATH` (no subprocess is run).

```yaml
needs:
  - command: gh
    why: reads PRs, issues and CI status        # optional
    hint: brew install gh && gh auth login     # optional
  - jq                                          # short form: just the command
```

A command is a plain executable name (no path, no spaces); anything else,
or a `needs:` that isn't a list, fails the install. A need applies to the
whole bundle.

Where a missing need shows up:

- `chi bundle install` / `upgrade` (and `--dry-run`) print one line per
  missing command, then install anyway:
  `needs gh: not found on PATH (brew install gh && gh auth login); installed anyway`.
- `chi bundle status <name>` lists every need:
  `needs gh (reads PRs, issues and CI status) [ok]` or
  `needs gh [not found]: brew install gh && gh auth login`.
- In the system prompt, the index line of each of the bundle's memories
  gets `[needs gh: not found on PATH]` when a need is missing (nothing when
  all are found). The check runs whenever the prompt is built: at session
  start, and again after a model or profile switch. A blank-name
  `memory_read` shows the index without the marker.

The two checks can disagree. `chi bundle status` looks at the `PATH` of
the shell it runs in; a worker started by the desktop helper or `chi send`
can have a shorter one (no `/opt/homebrew/bin`, say). The marker in the
prompt is the worker's own check, and it's the one that counts for a
session.

A `PATH` lookup can't tell that `gh` is logged out or broken, so the memory
itself says what to do when its command fails. Put it in the first lines:

```markdown
# gh helper

Needs the `gh` command (GitHub CLI), logged in. If `gh` is missing or not
logged in (a "command not found" or an auth error), tell the user and stop;
don't try to scrape github.com instead.
```
