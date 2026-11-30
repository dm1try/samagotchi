# The knowledge bundle: store, catalogs, refresh, adapters

The user side is [bundles.md](../bundles.md#the-knowledge-bundle). The code is `lib/samagotchi/bundles/knowledge/`:
`plugin.rb` (the tools, `/knowledge`, the hooks) and its parts, loaded first in this order: `store.rb` (`Store`),
`query.rb` (`Query`), `chunker.rb` (`Chunker`), `adapters.rb` (`FolderAdapter`, `MemoriesAdapter`), `catalog.rb`
(`Catalog`), `refresh.rb` (`Refresh`), `query_log.rb` (`QueryLog`). It is written only against the plugin API: the
core seams it needs are `chi.tool(declare:)` ([plugins.md](../plugins.md#declare-which-kits-declare-it); the three
seats are in [engine.md](engine.md#toolsurface)) and `ctx.project`.

## The store: the sqlite3 CLI

One SQLite file per catalog, `index.db`, through the system `sqlite3` CLI (no gem: nothing to build on a user's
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
  `File.realpath`ed (and `ctx.data_dir` once), and `index.db` is made in Ruby first with `CREAT | EXCL | NOFOLLOW`,
  mode 0600 (`-wal` / `-shm` inherit it); folders are 0700.
- **Searches read-write under `pragma query_only=1`**, not `-readonly`: Apple's `-readonly` fails on a WAL db whose
  `-wal`/`-shm` are gone (another binary, a restore, deleted them). A search takes no lock and never waits on a
  writer (WAL). `-json` prints nothing (not `[]`) for no rows.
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

A schema version other than `Store::SCHEMA_VERSION` drops the file and builds it again (re-creatable data). Writes
are `begin immediate` transactions of at most 1.5 MB of JSON each (`pragma busy_timeout=2000`), under the catalog's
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
  system/                   the same, for sessions in no project
  catalogs/<name>/          the same, for named catalogs
```

- `Catalog.locate`: `catalog: NAME` (`[a-z0-9][a-z0-9-]{0,31}`, not `system` or `projects`) → `catalogs/NAME`; else
  `ctx.project.key` → `projects/<key>` (a key that isn't a safe path segment becomes `p_<sha256 prefix>`); else
  `system/`.
- `catalog.json` holds the sources (name, kind, location, max_age, why, globs, refreshed_at, last_error, items,
  chunks, skipped counts), `removed_defaults`, `seeded` and notes. It is read without a lock and written
  (`AtomicFile.write`, 0600) only under `index.lock`, which every index write takes too.
- **Defaults**, seeded once at a project or system catalog's first use: `project-docs` (kind folder, the project
  root, `FolderAdapter::DOCS_INCLUDE`, tracked only; only when the root is in a git work tree, else a note) and
  `chi-memories` (the project's and the system memories dirs; the system catalog the system dir only). A named
  catalog has none. A removed default stays removed.

## Refresh: at search time only

- **When:** only when `knowledge_search` (or `knowledge_add`, for its source) runs. The stale check reads
  `catalog.json` only (`now - refreshed_at > max_age`): a fresh source costs no walk and no `stat`.
- **Budget:** the selected stale sources refresh on a thread the search waits for at most `refresh_budget_ms` (1500;
  `knowledge_add` 10 s for its own source). Past it the answer is read from the index as it is, the age line says
  `refreshing now`, and the thread finishes. It is handed `ctx.cancel_controller` (a cancelled turn stops it between
  groups of 200 items) and is **not joined at worker exit**: a killed `sqlite3` child is safe under WAL, and the next
  refresh redoes that batch.
- **Locks:** `sources/<name>.lock`, `flock` without waiting, per refresh: one held elsewhere (another worker) is
  skipped (`refreshing elsewhere`). `index.lock` exclusive around each write transaction and `catalog.json` write.
  Readers take none.
- **Diff:** an adapter lists items with a `sig` (a file's `mtime:size`); only items whose sig changed are read and
  re-chunked, the gone ones deleted by `chunk_map`.
- **Failures** stay on the source (`last_error`, its time) and show in the age line; old rows stay searchable.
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

## Participants

`ctx.turn_author` set: `knowledge_search` drops the `chi` sources before the query (a `sources:` of only chi ones is
refused; the age line says they were left out) and refuses `catalog:` (a named catalog spans projects; the participant
was invited to one session). `knowledge_add` / `knowledge_list` / `knowledge_remove` refuse. A participant's `/` line
is a 403 already, so `/knowledge` is the owner's.

## The query log and the embeddings gate

`queries.jsonl` beside the index, 0600, one line per search: `at, session_id, toolkit, model, catalog, query, words,
sources, since, hits, top (pointers), stale (names), ms, author (owner|participant)`. An `after_tool_call` hook
appends the **next 3 tool calls of the same turn** after a search, raw: `{after: <the search's at>, tool, arg}`
(`arg`: the call's `path` / `name` / `url` / `query`, at most 200 chars); a `before_turn` ends the count. At 5 MB the
file moves to `queries.1.jsonl` (one kept). Nothing is classified in the bundle: an offline script reads it when the
Build 3 gate (embeddings) is checked: after ≥ 4 weeks and ≥ 100 owner searches, embeddings are planned only if ≥ 10 %
of searches are re-searched where the second query hit what the first missed, and a hand check finds most of those
are meaning misses.
