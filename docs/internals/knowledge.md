# The knowledge bundle: store, catalogs, refresh, adapters

The user side is [bundles.md](../bundles.md#the-knowledge-bundle). The code is `lib/samagotchi/bundles/knowledge/`:
`plugin.rb` (the tools, `/knowledge`, the hooks) and its parts, loaded first in this order: `store.rb` (`Store`),
`query.rb` (`Query`), `chunker.rb` (`Chunker`), `adapters.rb` (`FolderAdapter`, `MemoriesAdapter`),
`chi_adapters.rb` (`SessionsAdapter`, `ContextAdapter`), `github.rb` (`GithubAdapter`), `catalog.rb` (`Catalog`),
`refresh.rb` (`Refresh`), `query_log.rb` (`QueryLog`), `vectors.rb` (`Vectors`),
`fast_scan.rb` (`FastScan`), `embedder.rb` (`Embedder`), `move.rb` (project moves). It is written only against the plugin API: the core seams it
needs are `chi.tool(declare:)` ([plugins.md](../plugins.md#declare-which-kits-declare-it); the three seats are in
[engine.md](engine.md#toolsurface)), `ctx.project`, `ctx.sessions.list` / `present_ids` (`SessionStats.summaries`,
the listing reflect's counts read too), `ctx.redact` and `ctx.context.snapshots`.

## The store: the sqlite3 CLI

One SQLite file per catalog, `index.db`, through the system `sqlite3` CLI (no SQLite gem: nothing to build on a user's
machine or a pod). Every run is

```
Open3.capture3(SQLITE, "-init", "/dev/null", "-safe", "-bail", "-nofollow", ["-json",] db, stdin_data: sql)
```

- **`-init /dev/null`**: with piped stdin the CLI still reads `$XDG_CONFIG_HOME/sqlite3/sqliterc` (and
  `~/.sqliterc`); a user's `.headers on` / `.mode box` would break the `-json` parse.
- **`-safe`** refuses `.shell`, `.system`, `.output`, `.once`, `.read`, `.import`, `.open`, `ATTACH`, `writefile()`,
  `readfile()`, `edit()`, `.save`, `.backup`, `.cd`. So one catalog per call: no cross-file query.
- **Values are hex.** The SQL text is constant per operation and goes on stdin, never argv. Every value goes in as
  `cast(x'<hex>' as text)`: a batch is one hex-literal JSON array read with `json_each`, and the FTS5 MATCH string
  (which the bundle builds, `Query`) is hex too. A title like `x'; drop table items; --\n.shell echo PWNED` is stored
  as text. Numbers (`since`, `limit`) are `Integer()`s.
- **`-nofollow`** refuses a db reached through a symlinked path and can't create one. So the catalog folder is
  `File.realpath`ed (and `ctx.data_dir` once), and the db is made in Ruby first with `CREAT | EXCL | NOFOLLOW`,
  mode 0600 (`-wal` / `-shm` inherit it); folders are 0700. It is made as `index.db.new`, given its schema (WAL,
  checkpointed, its `-wal`/`-shm` removed) and renamed to `index.db`: a search finds no db or a whole one, never an
  empty file (`no such table`) or one switching to WAL.
- **Searches read-write under `pragma query_only=1`**, not `-readonly`: Apple's `-readonly` fails on a WAL db whose
  `-wal`/`-shm` are gone (another binary, a restore, deleted them). A search never waits on a write transaction
  (WAL). `-json` prints nothing (not `[]`) for no rows.
- **Every run starts `.timeout 2000`** (`Store::BUSY_MS`; the dot-command, since `pragma busy_timeout` prints a row
  into `-json`). Each run is its own process, so each is often the db's sole connection, and a sole connection takes
  an exclusive lock when it opens (WAL recovery) and closes (the checkpoint) the db. With no busy timeout a search
  meeting that lock answered `database is locked` (CI saw it; a stress loop of searches beside a writer, ~1 in 4).
  The lock lasts a few ms; the timeout waits it out (and a writer, for another's transaction).
- **The load probe** (`Plugin#probe`, once per worker at plugin load, a few ms) runs the real shapes in `:memory:`:
  an FTS5 table, a hex `json_each` insert, a `snippet()`/`bm25()` select with a hex MATCH. A CLI that fails it gets no
  tools (no dead `:always` tool in every session), one `Log.warn`, and `/knowledge` says why. `needs: [sqlite3]` is
  advisory.

```sql
create table items(id integer primary key, source text, key text, title text, ptr text, url text, path text,
                   updated_at integer, sig text, unique(source, key));
create table chunk_map(chunk integer primary key, item integer, line integer);
create virtual table chunks using fts5(title, body, tokenize='porter unicode61');   -- no prefix= (+33 % size)
create table meta(k text primary key, v text);                                      -- the schema version
```

An older schema version than `Store::SCHEMA_VERSION` drops the file and builds it again (re-creatable data). A
**newer** one (a newer chi's index; its workers and this one's share a catalog) is left as it is (H3, audit r24): the
version is read first with `pragma query_only=1` (`Store#schema_version`, `#newer?`: a number above this chi's), so
nothing is written, made or `rm_f`ed; `Store#ensure_schema!` raises `Store::NewerSchema` with one `Log.warn`
(`knowledge_newer_index`), so the refresh fails on its source (`last_error`, the age line: "a newer chi's index … restart
this session on the newer chi") and the meaning pass stops; the search still reads the index as it is. `Refresh#sweep`,
`knowledge_remove` and a moved source's `clear_rows` delete no row in it (a removed source's rows stay, filtered at
search). Writes
are `begin immediate` transactions of at most 1.5 MB of JSON each (the 2 s busy timeout), under the catalog's
`index.lock`.

**The query** (`Query`): words with no letter or digit are dropped (`"login" AND "--"` finds nothing; an empty MATCH
is a syntax error: an empty query is refused), each kept word quoted, the last also a prefix (`"sqli"*`), joined by
AND; under 3 hits an OR pass fills up, ranked after. Ranking is `bm25(chunks, 5.0, 1.0)` (title, body), ties by the
newer item; one hit per item.

**The chunker** (`Chunker`): at most 1,500 chars on line boundaries, a markdown heading starts a chunk, its title is
the file's name and the nearest heading; text is scrubbed to valid UTF-8; a NUL in the first 8 KB is binary, skipped.

## Catalogs

```
$XDG_STATE_HOME/samagotchi/plugins/knowledge/      (ctx.data_dir, realpath'd once; dirs 0700, files 0600)
  projects/<project key>/   catalog.json  index.db (+ -wal, -shm)  queries.jsonl  index.lock  sources/<name>.lock
                            clones/<owner>__<repo>__<digest>/   (a github source's shallow clone)
  system/                   the same, for sessions in no project
  catalogs/<name>/          the same, for named catalogs
```

`chi project init` moves `projects/<key>` and leaves its old-name link, while `--new-id` leaves the folder in place for a fresh start; the Knowledge page skips that link so it does not count the catalog twice.

- `Catalog.locate`: `catalog: NAME` (`[a-z0-9][a-z0-9-]{0,31}`, not `system` or `projects`) → `catalogs/NAME`; else
  `ctx.project.key` → `projects/<key>` (a key that isn't a safe path segment becomes `p_<sha256 prefix>`); else
  `system/`.
- `catalog.json` holds the sources (name, kind, location, max_age, why, globs, `gen` (stamped by each add, checked by `Refresh#current!`), refreshed_at, last_error, items,
  chunks, skipped counts; a github source's `clone`, a sessions or context source's `project_root`, `listed_at`),
  `removed_defaults`, `seeded`, a project catalog's `root` and notes. It is read without a lock and written
  (`AtomicFile.write`, 0600) only under `index.lock`, which every index write takes too.
- **Defaults**, seeded once at a project or system catalog's first use: `project-docs` (kind folder, the project
  root, `FolderAdapter::DOCS_INCLUDE`, tracked only; only when the root is in a git work tree, else a note) and
  `chi-memories` (the project's and the system memories dirs; the system catalog the system dir only). A named
  catalog has none. A removed default stays removed.
- **Moved project folders:** after `seed`, search, list and add follow a project catalog's old `root` (else a source's
  `project_root`, else the note-only `project-docs` root). If that root is gone, or a symlink to the new root, folder
  locations below it move to `ctx.project.root`; a new `gen` and no `refreshed_at` make them due, while `listed_at` and
  indexed rows stay. Hits use the current source location. An old real folder, a refused or escaping new location, or a
  duplicate location is left alone; the root and note are still updated when the move is valid. Named catalogs do not
  follow a project move.

## Refresh: at search time only

- **When:** only when `knowledge_search` (or `knowledge_add`, for its source) runs. The stale check reads
  `catalog.json` only (`now - refreshed_at > max_age`): a fresh source costs no walk and no `stat`.
- **Budget:** the selected stale sources refresh on a thread the search waits for at most `refresh_budget_ms` (1500;
  `knowledge_add` 10 s for its own source), sessions sources last (a first listing reads every session file). A
  `github` source refreshes on a thread of its own the search never waits for (`Refresh.new(background:)`), unless
  it is its own `knowledge_add`. A named catalog's sessions or context source refreshes only from a session in the
  project recorded at its add (`project_root`): `ctx.sessions` / `ctx.context` read the calling session's project. A
  project catalog follows its own move instead of applying that boundary. Past it the answer is read from the index as it is, the age line says
  `refreshing now`, and the thread finishes. It is handed `ctx.cancel_controller` (a cancelled turn stops it between
  groups of 200 items) and is **not joined at worker exit**: a killed `sqlite3` child is safe under WAL, and the next
  refresh redoes that batch.
- **Locks:** `sources/<name>.lock`, `flock` without waiting, per refresh: one held elsewhere (another worker) is
  skipped (`refreshing elsewhere`). `index.lock` exclusive around each write transaction and `catalog.json` write.
  Readers take none.
- **A source changed under a refresh** (H2, audit r24): `knowledge_add` stamps the source a new `gen` (a random hex;
  added again, it also drops `refreshed_at`, so it is due), and `knowledge_remove` deletes its rows and its record under
  one hold of `index.lock`. A refresh keeps the `gen` it started with and checks it, under `index.lock`, after its
  listing, before each index write (`Refresh#current!`) and in its record: a source removed or added again since (an add
  from another project, other globs) stops the refresh (`Refresh::Dropped`, state `:elsewhere`) with nothing put, deleted
  or recorded, so no row of the removed source comes back and no `listed_at` lands on the new record; the next search
  refreshes the new one. A github clone the stopped fetch renamed into place goes (`GithubAdapter.drop_clone`, the `dropped:`
  callable) unless a source still names it. A source from before `gen` has none (nil matches nil); an older bundle's
  worker neither stamps nor checks it. No add or remove waits on a source lock.
- **Diff:** an adapter lists items with a `sig` (a file's `mtime:size`, a blob sha, a session's `updated_at`, a
  snapshot's revision); only items whose sig changed are read and re-chunked, the gone ones deleted by `chunk_map`.
  An adapter with `#gone(old_keys)` lists only what changed (the sessions one, since the source's `listed_at`, the
  start of its last good refresh, less 2 s; dropped when the source is added again, and ignored when the index holds
  no rows for it, so a rebuilt or deleted index lists in full) and says itself which old keys are gone. An adapter with `#chunks(item)`
  makes its own chunks (a session's: `line` = the message index).
- **Failures** stay on the source (`last_error`, its time) and show in the age line; old rows stay searchable. After a
  search refresh, a selected folder source whose location is not a directory produces one warning per worker per
  catalog/source/location. It says the folder is gone, gives the results date when refreshed (or says nothing is
  indexed), and asks chi to remove it and add a new path if it moved. If `knowledge_remove` is not declared, it also
  names `/toolkit add knowledge_remove knowledge_add`. Participants get none. `/knowledge` keeps showing the path and error.
- A participant's search refreshes only the sources it selected (never a chi one).

## Adapters

`items → [Item(key, sig, title, ptr, url, path, updated_at)]`, `text(item) → String | nil`, `skipped → counts`.

- **`FolderAdapter`**: inside a git work tree its tracked files only (`git -C DIR ls-files -z`, env
  `GitEnv::UNSET`), else a `Find` walk skipping dot folders, `node_modules`, `vendor`, `tmp`. Each file through
  `File.lstat`: a symlink is never followed, a file whose realpath leaves the root is skipped, so is one
  `ctx.project.secret_name?` names (on its path relative to the root: the denylist's name half, `ReviewPaths
  .secret_name?`), one over 1 MiB, past `max_files` (20,000). `knowledge_list` shows the counts, never names. Root
  refusals (`FolderAdapter.refusal`): `/`, the home folder or above, anything under (or holding) `ctx.project.chi_dirs`
  or the memories dirs (chi data goes through kind `chi`, so the participant rule holds), and a root
  `ctx.project.secret_root?` matches (`~/.ssh`). The guardrail votes first through the tool's `targets:` (a folder's
  `{ paths: [location] }`, a read); the adapter re-checks.
- **`MemoriesAdapter`**: the top-level `.md` files of `ctx.project.memories_dir` and `system_memories_dir` (not
  `index.md`, not `.trash` or other folders), an overlay (`name.<model-key>.md`) under its memory's name. Pointer
  `memory_read NAME scope`.
- **`GithubAdapter`** (`github.rb`): `GithubAdapter.parse` is the location's only door (D1): `OWNER/REPO[@REF][:SUBPATH]`
  or `https://github.com/OWNER/REPO[/tree/REF[/SUBPATH]]`; `OWNER` `[A-Za-z0-9][A-Za-z0-9-]{0,38}`, `REPO`
  `[A-Za-z0-9._-]{1,100}` and not `.`/`..`, no part starting with `-`, `REF` with no `..`, whitespace or control
  characters and `git check-ref-format --allow-onelevel REF` (argv) passing, `SUBPATH` relative with no `..` segment.
  `REF` is a branch or a tag: it goes to `clone --branch`, which takes no commit sha. The URL form's `/tree/REF/PATH`
  can't tell a branch with a `/` from its path (`feature/x` reads as branch `feature`, path `x`): that one is
  `OWNER/REPO@feature/x:docs`.
  The clone is `clones/<owner>__<repo>__<digest of the location>/` (two refs of one repo, a case-insensitive disk):
  `git <SAFE> -c credential.helper= -c 'credential.helper=!gh auth git-credential' clone --depth 1 --single-branch
  --no-tags [--branch REF] -- https://github.com/OWNER/REPO.git DIR.partial`, renamed into place (plain git, gh only
  as the credential helper: no gh subcommand whose flags differ between gh versions, `gh repo clone --no-upstream`
  being 2.90+; a public repo clones without a gh login, a private one fails with git's first `fatal:` line). Origin
  is the https URL the pull fetches; a clone an older bundle made through `gh repo clone` keeps its own origin and
  pulls as before. `SAFE` (`GithubAdapter::SAFE`, a `-c` each on every git spawn, the clone's included; a `-c` isn't
  saved in the clone's config, so each later spawn passes them again): `core.hooksPath=/dev/null`, `core.fsmonitor=false`, `protocol.allow=never`,
  `protocol.https.allow=always`, `protocol.ssh.allow=always`, `submodule.recurse=false` (no `file://`, `ext::` or
  other transport a repo's config could name; the spec's git wrapper alone adds `protocol.file.allow=always` for
  its `file://` origin, and an `insteadOf` reading the GitHub URL as it). A pull: `git <SAFE> -C DIR -c credential.helper= -c 'credential.helper=!gh auth
  git-credential' fetch --depth 1 --no-tags origin -- REF|HEAD`, then `reset --hard FETCH_HEAD`; a failing one
  clones again. Every spawn: no shell,
  env `GitEnv::UNSET` + `GIT_TERMINAL_PROMPT=0` + `GIT_LFS_SKIP_SMUDGE=1`, its own process group killed after 120 s.
  The listing is `git ls-tree -r -z --full-tree HEAD` (blob shas are the sigs): symlinks (120000) and submodules
  (160000) skipped, then the folder rules on the clone-relative path. Pointer `OWNER/REPO:path:line`, URL
  `https://github.com/OWNER/REPO/blob/<commit>/<path>#L<line>` (a participant's `read` of the clone, under chi's
  state dir, is denied; the URL isn't). `updated_at` is the HEAD commit's time. `knowledge_remove` deletes the clone.
- **`SessionsAdapter`** (`chi_adapters.rb`): `ctx.sessions.list(changed_since:)` (`SessionStats.summaries` of the
  session's project, or of no project: no test_run or scratch session, archived ones kept), each changed session read
  with `ctx.sessions.read` (the saved file, or a live worker's snapshot), each message read by `ctx.speaker`: the
  owner's (`:owner`) with no kind or `input`, the model's (`:model`) with no kind; never `tool_response`, a steer, a
  system note or `thinking`, a sender's or a plugin's line, nor the user lines chi writes (`:chi`: a kind-less `!cmd`
  line or `/more no`'s reason line). **A participant's turn goes whole** (H1, audit r24): from an opening (a
  message with a `turn_id`, or `turn_start`) that `ctx.speaker` reads as `:participant` to the next opening, their
  prompt, the model's answers and any line merged into it (a live snapshot's merged input has no kind and no
  `turn_id`, so it never ends one: the rule drops more, never less); a participant's line merged into the owner's
  turn goes alone. An item's sig is `"<RULE>:<updated_at>"` (`SessionsAdapter::RULE`, now `"2"`). **The old-rule
  sweep:** every search or add of the catalog (`Refresh#sweep`, the end of each `Refresh#run`, over every sessions
  source of the catalog, whatever the call selected, the source's age, project or the call's budget) deletes its rows whose sig lacks the prefix (indexed before the rule, a participant's text with
  them; `#sweep_old_rule`, under the catalog lock) and clears its `listed_at`; `Plugin#adapter_for` lists in full
  while any such row is left, so only those sessions are re-chunked, and a listing cut short stays full until one
  completes. A stale worker on the older bundle writes unprefixed sigs again, swept at the next search. Every message's text and the
  session's title go through `ctx.redact` ([plugins.md](../plugins.md#the-context-ctx)) before they are chunked: a
  key by shape (`sk-…`, `ghp_…`, …) or by name (`token=…`) is stored as `[redacted]`, and home as `~`. An error in
  `ctx.redact` fails the refresh (the source's `last_error`): nothing of that session is stored, and the next search
  tries again. Chunks of
  ≤ 1,500 chars, `line` = the index of the message a chunk starts at. Pointer `s:<id>`, rendered `knowledge_search
  open: s:<id>#<line>`. `#gone` = the old keys not in `ctx.sessions.present_ids`. A session that can't be read
  (`ctx.sessions.read` raising) keeps the source's `listed_at` at its `updated_at` (`Refresh`: the min of the
  listing's start and each unread item's), so the next listing reads it again. A named catalog's source added again
  from another project (its `project_root` changes) drops its rows first: they are the old project's, which no id
  sweep removes (`present_ids` is every saved session, not one project's). **The id sweep:** the same `Refresh#sweep`
  deletes the rows of ids no longer in `present_ids` (~2 ms, plus one `sqlite3` run for the schema check per call of
  a catalog with a sessions source) before the query: a search of the docs alone, or a `knowledge_add`, purges a
  deleted session's text too (H4 (a), audit r24; before, only a search selecting the sessions source did). Not on a
  participant's turn (their search reads no chi source). A catalog no one searches or adds to keeps the rows until
  then: there is no purge at delete time. The
  searching session's own rows are excluded in the query (`Store#search(skip:)`: a project catalog is shared, so
  another session indexes yours). Measured here: listing 407 session files 0.2 s; `Session.load` of this project's 171
  sessions 0.3 s (15,556 user/model messages, 1.4 M chars; `ctx.sessions.read` also asks a running worker for its
  snapshot, not measured): a source's first, full listing costs about 0.5 s before the chunking and the index
  writes, which is why sessions refresh last and past the budget finish in the background.
- **`ContextAdapter`**: `ctx.context.snapshots` (this project's sources and its sessions' own; read-only, never a
  command), one item per source with a text, key `project/<name>` or `session:<id>/<name>`, sig its revision. A hit
  reads `context_read NAME` when this session has that source attached at that scope (`ctx.context.list`), else
  `knowledge_search open: c:<key>#<line>`. Not redacted: it is a fetched outside text, like a folder's or a
  repository's file (secret-named files are skipped, contents kept), and a redaction that joins a private key's
  lines would move the `c:<key>#<line>` pointers off `context_read`'s lines.
- **`open:`** reads `Store#chunks_of(key, sources:)` (the chunks of that item in the catalog's chi sessions or
  context sources). A long message's pieces share its line, so a pointer past a line's first chunk is
  `#<line>.<part>` (`Store#search` returns each row's `part`); `open:` shows the chunk at the pointer (else the last
  one before it) and the rest of its line's while they fit 4 KB, with the pointers of the chunks before and after. From the index only; an `s:` pointer at a session no longer in `ctx.sessions.present_ids` is refused before its
  rows are read (a session deleted since the last search's sweep). It writes no query-log line (it is logged as a
  follow-up of the search before it).

## Participants

`ctx.turn_author` set: `knowledge_search` drops the `chi` sources before the query (a `sources:` of only chi ones is
refused; the age line says they were left out) and refuses `catalog:` (a named catalog spans projects; the participant
was invited to one session). `open:` refuses (every pointer it reads is chi data). `knowledge_add` /
`knowledge_list` / `knowledge_remove` carry the bundle privilege `knowledge.manage`
(`chi.tool(privilege:)`: the pair boundary refuses them on a
participant's turn, no owner ask; the handlers have no participant check of their own). A participant's `/` line
is a 403 already, so `/knowledge` is the owner's.

## The query log

`queries.jsonl` beside the index, 0600, one line per search: `at, session_id, toolkit, model (the id the session's host runs; `model_configured` beside it when the
session's ref is another text, `model_unknown: true` when no id is known), catalog, query, words,
sources, since, hits, top (pointers), stale (names), ms, author (owner|participant), prev` (the `at` of the same
session's previous search in this turn, in any catalog; `null` for a turn's first: kept apart from the follow-up
count, cleared by `before_turn`, so a line with the key is one "searched again" can be said of exactly), and, only when `embed_url` is
set, `rank` (`words` | `meaning`), `meaning_rank` (`and` | `or_fill`, on a `meaning` line only), `embed_ms` (the query's embedding) and `scan_ms` (the vector read, scan and
re-rank: how a catalog outgrowing meaning search's v1 shows), and `scan: "c"` only when the chi-knowledge-ext gem did
the scan (a line without it says nothing of who scanned: a worker of an older release never writes it). An `after_tool_call` hook
appends the **next 3 tool calls of the same turn** after a search, raw: `{after: <the search's at>, tool, arg}`
(`arg`, at most 200 chars: a plugin tool's `path` / `name` / `url` / `open` / `query` argument; a built-in's
target, the flattened call's (`Tools::BuiltinCalls.build`) `path`, else its main argument in `content` (`read`'s
path, `execute`'s command; a `write` logs its file, never its body), never the tool's name; a `knowledge_search
open:` is a follow-up, a new search is not); a `before_turn` ends the count. At 5 MB the
file moves to `queries.1.jsonl` (one kept). Nothing is classified when it is written: the knowledge page reads it
("The page" below).

## The page

`scripts/knowledge.rb`, the bundle's page (`pages: [knowledge.rb]`, a `scripts:` sha; the user side is
[bundles.md](../bundles.md#the-knowledge-bundle)). It runs in the page runner, not as the plugin: it loads none of
the plugin's parts (only the page script is sha-checked for a run), so it copies what it needs: the `sqlite3` path
lookup (the `sqlite3` setting, else `/usr/bin/sqlite3`, else PATH) and a few lines of SQL.

**Data.** `runtime.data_dir` (`Paths.plugin_data_dir`, the folder `ctx.data_dir` names), realpath'd by the page
(`-nofollow`) and never created. Every folder under `projects/*`, `system` and `catalogs/*` holding `catalog.json`,
a log or `index.db` is a catalog (labelled `project <folder>`, `system`, `catalog <name>`). Per catalog, all read
without a chi lock: `queries.1.jsonl` then `queries.jsonl`, line by line (an unparsable line, a writer mid-line, is
skipped); `catalog.json` as the plugin reads it; `index.db` through the `sqlite3` CLI with the plugin's flags
(`-init /dev/null -safe -bail -nofollow -json`, `.timeout 2000`, `pragma query_only=1`): one run for the shape
(`vec` table, `chunk_map.hash`, chunks, `meta` `vec_model` and `vec_error`) and, once meaning search ran, one more for
the chunks with a `vec` row. sqlite's own brief open/close locks remain (the store's header). It is the first shipped
page to run a command; the runner's deadline KILLs its whole group, `sqlite3` included. A catalog that fails to read
(a log, an index, a `catalog.json`) gets a health line and the rest renders.

**Joins.** A follow-up joins its search by `after == at` in the same catalog's log. "Searched again" is exact: a
search whose `(session_id, at)` a later search names in `prev`, across every catalog's lines; it is counted only
over lines that have the `prev` key ("—" before it). A search's first follow-up is its kind, in this order: opened a
hit (about: a `knowledge_search open:`, or the follow-up's `arg` naming one of its `top` pointers: a path or its
file name of 3+ characters, a session's 8-char id prefix for `s:`, a memory's name for `memory_read NAME scope`, a
`c:` key ending in the arg or the arg holding the key), read something else (`read`, `memory_read`, `context_read`),
grep / find (`execute` starting with `grep`, `rg`, `find`, `ag`, `git grep`), other command, other tool; with no
follow-up, searched again (from `prev`), else nothing logged. Rankings: no `rank` key is "meaning off", `rank: words`
"words (fallback)" (the meaning side didn't answer), `meaning` by `meaning_rank` (none, from before the key: `and`).

**By toolkit.** Searches go under the kit their line names (`toolkit`), so they add up to the head's count. Sessions
come from `runtime.sessions(project: :all)` over the days since the log's first search (capped by the retention: the
note prints the days read), each under its newest turn's `toolkit` label without the session's own `+tool -tool`;
none saved is "unknown (older)", never guessed from the log, which would know only the sessions that searched. One
with no turn in the window, or with `-knowledge_search`, is left out. "Searched" is a search of that session in the
log within those days, not a tool count (an `open:` or a failed call is no search).

**Blocks** (10 at most, whatever the catalogs): the head text; the health text (one block, catalogs with a problem
first, cut at 10,000 bytes with "+N more catalogs"; the scan warning when the last completed ISO week's median
`scan_ms` is over 300, `SCAN_WARN_MS`, commented with the latency budget); Ranking; its footnote; By toolkit; its
note; After a search; Week of (the newest 12 ISO weeks, local time); Last searches (30, newest first: When, Catalog
when more than one, Query cut at 120, Hits with 0 as "none", Ranking, Then, Searched again); Source: catalog (failing
first, 40 rows, then a "+N more sources" row). As `--format lines` prints it, the page stays under 40,000 characters
and 60 KB with 60 catalogs of 30 sources (the spec).

**`mask`** (`settings: {…, mask: boolean}`): anything but `false` or no value masks (fail closed). Catalogs read
`catalog N`, sources `source N`, toolkits outside `KITS` (chi's own and the coordinator bundle's) `own kit N`, weeks
`week 0 / -1 …`, every error "yes" or a fixed label ("index unreadable"), no date, no model label, no Last searches
table; a raised error anywhere becomes one fixed message (`cause: nil`), so no exception text can quote a query or a
path. The runner's `ran_at` line in `--format lines` is outside the script. The setting masks this machine's chi web
page too. `output.json` is 0600 for every page (`Pages::Store#write`).

**Spec:** `spec/knowledge_page_spec.rb` (a real runner process over fixture catalogs, an `index.db` made with the real
`sqlite3`, times relative to this ISO week's Monday at noon UTC with `TZ=UTC`, a golden with dates masked,
`SAMAGOTCHI_SKIP_SQLITE` honoured).

## Meaning search (`embed_url`)

Off unless `bundles: knowledge: embed_url:` names a local OpenAI-style embeddings server (`llama-server
--embeddings` with EmbeddingGemma 2; chi never starts it). The eval behind it (chi's docs, memories and plans,
12,122 chunks): the right document in the top 5 for 6 of 35 reworded queries by keyword, 18 of 35 with this
ranking; exact-identifier queries 8 of 8 either way, more of them at rank 1.

**Unset means untouched.** With no `embed_url`: `Store.new`'s callers and `PUT` are unchanged; `ensure_vectors!` and
the pass never run (search, add, refresh); `find` keeps its OR fill; the query log gets no meaning-search key; `/knowledge` no
new line; `PROBE` is unchanged (no `sha3`: an older `sqlite3` must not lose the whole bundle). A spec holds this
(`tools_spec.rb`, "changes nothing with embed_url unset"). A db that had meaning search on once keeps its `hash`
column and `vec` table when the setting is removed; nothing reads them.

**When it is off though set:** a URL whose `URI#hostname` isn't `127.0.0.1`, `::1` or `localhost` (indexed text is
third-party and private: it never leaves the machine), or a `sqlite3` whose `sha3()` fails under `-safe` (checked
once at load, only when `embed_url` is set): one `Log.warn`, `/knowledge` says why (`meaning search off: …`),
search works as without it. The texts are `Embedder`'s (`Embedder.refusal`, `Embedder.no_sha3`). `embed_model`
(default `embeddinggemma-2`) is a label stored with the vectors; a change drops and rebuilds them.

**The store** (additive; `SCHEMA`, `PUT`, `DELETE_GONE`, `search` and `Refresh` don't know it, and
`SCHEMA_VERSION` stays: a bump would drop every index while `catalog.json` still calls its sources fresh):

```sql
alter table chunk_map add column hash text;                           -- the pass adds it when missing
create table vec(hash text primary key, short blob, full blob);       -- signed bytes: 256 and 768
-- meta: vec_model (the label), vec_error (the last pass's failure, for every worker)
```

A vector is keyed by a **hash of its chunk's text**, not by chunk id: `PUT` allocates ids from `max(rowid)`, so an id
is reused when the last chunks are deleted, and a previous release's worker may delete and re-put chunks at any
time. The pass fills the hash in SQL, in one statement (`Store::HASH_CHUNKS`: the first 32 hex of
`sha3(title || char(10) || body, 256)`, the CLI's own function, which works under `-safe`), so a hash never names
another text; a chunk any writer puts later has `hash` NULL and is found by its words until the next pass. A db
without `vec` or `hash` (never passed, or rebuilt by `build!`) reads as "no vectors" (`Store#vectors?`), never an
error. Vectors go in as blob literals (`put_vectors`; `unhex()` needs SQLite 3.41, Debian 12 has 3.40): the only
values in SQL text that aren't hex `cast`s, safe because a hash must match `/\A[0-9a-f]{32}\z/` and the method makes
the hex itself.

**The pass** (`Embedder#pass`): one per catalog across workers (`embed.lock`, `flock` without waiting; held → it
returns). `Catalog#lock` (blocking, not re-entrant) is held only around a `Store` write, never around HTTP, never
nested. Steps: the schema and `ensure_vectors!`; `reset_vectors` when `vec_model` differs; `hash_chunks`; then rounds
of `pending(64)` → requests of 16 texts at once (timeout 30 s; the model card's form `title: … | text: …`) →
`put_vectors`, until none are pending; `sweep_vectors` (rows no hash names). A request that fails is asked again one
text at a time: a text the server rejects or times out on alone, while it still embeds a known text (`Embedder::CHECK_TEXT`), gets a
row with NULL vectors (done, never asked again, left out of the scan), so one chunk can't hold coverage down; a
server that doesn't answer (refused, timed out, cancelled), or rejects the known text too (no `--embeddings`,
another model's dimensions), ends the pass, and sets `vec_error`, which a finished pass clears; the round's other
requests are waited for and what they got is written first (no request outlives the pass's `embed.lock`). The
sweep hashes again first, so an item re-put during the pass keeps its text's vector. The plugin starts
a pass at the end of every `knowledge_search` and `knowledge_add` in a catalog (`Plugin#start_pass`, through the
`@spawn` seam: `Thread.new`, inline or nothing in specs), unless one is running in this worker; never waited for,
not joined at worker exit (a killed pass loses at most a round). Off the turn's thread `ctx.http` has no cancel,
only its timeout.

**A search** (`Plugin#ranked` → `#by_meaning`): `find` stays the answer whenever the vector side can't answer; any
`Store::Error` or `Embedder::Error` in it gives `find`'s answer and the line why (it never reaches the search's
`Error:`).

1. Under 90 % of the selected sources' chunks done (`MIN_COVERAGE`; done: a `vec` row, with or without a vector), or
   no vectors' tables: `find`, line `Ranked by words only: meaning search is still indexing (N of M chunks).`, or
   with `vec_error` set `Ranked by words only: <vec_error>; N of M chunks indexed for meaning.` No chunk in the
   selected sources: `find`, line `Ranked by words only: nothing is indexed yet.` (no query embedded).
2. The query embedded (`task: search result | query: …`, timeout 2 s, the turn's cancel). A failure: `find`, line
   `Ranked by words only: <the error>.`
3. The vector list: `short_vectors` (the search's `sources`, `since`, `skip`) → the best 100 by the
   256-d bytes (`FastScan#scan`: `Vectors.scan`, or the gem's C; The C scan below) → `full_vectors` → `Vectors.rerank` (768 d) → the best chunk per item, the first `limit × 5`.
4. The keyword list: the **AND pass only** (no OR fill: the vector list is the fill; in the eval the fill, merged in,
   cost 2 to 5 of 35 right answers, and the AND pass is what keeps identifiers at rank 1). With the setting
   `meaning_rank: or_fill` it is `find`'s list instead (the OR pass filling it, depth `limit × 5`), for an owner to
   try on their own data; an unknown value is `and`, with one `Log.warn` at load.
5. `Vectors.merge` (reciprocal rank fusion, K = 60, equal weights, by `[source, key]`) → the first `limit`. A hit's row
   is its keyword row (a real `snippet()`), else `chunk_rows` of its best vector chunk (the body's first 200 chars).
6. Line `Ranked by words and meaning (<embed_model>).` (under `or_fill`: `(<embed_model>, or-fill).`), plus
   ` N chunks not yet indexed for meaning.` under 100 %.

The line is the answer's last, after `Sources:`. The participant rules hold (the chi sources are dropped before
either list), as do `open:`, `since:`, `limit:`, `catalog:`, the sweeps and the own-rows skip. `/knowledge` adds
`meaning search: <model> · N of M chunks indexed[ · indexing now][ · last pass failed: …][ · meaning_rank "x" unknown, using and][ · scan: C (chi-knowledge-ext X.Y.Z)]`.

**The C scan** (`fast_scan.rb`, `Plugin::FastScan`): an optional gem, `chi-knowledge-ext`, does `Vectors.scan` in C.
No chi gemspec or Gemfile names it, so a chi under Bundler keeps Ruby's scan. `Vectors.scan` stays the reference.

- **The gem's side:** `require "chi_knowledge_ext"` defines `::ChiKnowledgeExt` with `VERSION`, `API` (1) and
  `scan_hex(hexes, query, keep)`: the rows' hex Strings, the query's numbers, how many to keep → the indexes of the best
  rows, best first (on a tie the lower index), all of them when `keep` is over the row count. The maths of
  `Vectors.dot`, so equal scores; of chunks that tie at the last place it may keep another than Ruby does (Ruby's
  order on a tie is not fixed). It raises `TypeError` or `ArgumentError` for other input.
- **Loading:** once per plugin load, only when meaning search is on. Not installed (a `LoadError` whose `path` is the
  gem's own, and RubyGems lists no such gem): nothing is said. Installed but not usable (not compiled for this Ruby,
  which RubyGems passes over as if it were not there; it raises, a `ScriptError` too; another `API`; no `VERSION`):
  one `Log.warn` `knowledge_ext_unusable`, Ruby's scan.
- **A failed scan:** an ext that raises, or returns anything but the right number of different row indexes, is followed
  by `Vectors.scan` on the same input. When that answers, the gem is at fault: one `Log.warn` `knowledge_ext_failed`,
  and the gem is dropped until the plugin loads again (in practice a worker restart). When that raises too, the input is at fault: its error goes up
  as without the gem, and the gem stays.
- **After installing or updating the gem,** the worker must restart. `/reload knowledge` loads nothing while the bundle
  on disk is the one that runs ("already running what is on disk"), and RubyGems in a running process doesn't see a gem
  installed since it looked.
- **Specs** need no gem: `spec/support/stand_in_ext.rb` puts a stand-in first on the load path (`ABSENT` for a machine
  without it). A new spec that turns meaning search on does the same.

**Costs** (measured in the eval on the Studio, 12,122 chunks, pure Ruby, nothing cached between searches): per search
+18 ms query embedding, +50 ms reading the 256-byte vectors out of SQLite (6 MB of hex JSON), +120 ms scan, ~+10 ms
small reads, minus the OR fill: ~240 ms against ~35 ms by words. Linear in chunks (~500 ms at 25,000). Memory:
transient only (~6 MB JSON + 3 MB packed per search). Disk: 1 KB per chunk. First pass ~155 chunks/s (four requests
at once, the server's `-np 4`); the server holds ~600 MB. The first follow-up when `scan_ms` grows: a per-worker
cache of the packed vectors, keyed by a `meta` revision. The C scan takes the scan's part only, not the read: on one
machine with 62,000 chunks the scan alone took 843 ms in Ruby and 17 ms in C, all scores equal.
