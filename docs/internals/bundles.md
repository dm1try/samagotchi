# Memory bundles: install, upgrade and build

How `lib/samagotchi/memory_bundle/` turns a bundle (a dir, git URL, zip or tar holding `manifest.yml`, `*.md`
memories and optional `guardrails/`, a plugin file and `scripts/`) into installed state, and back. The
user-facing side (what a bundle owns, profiles, needs) is in [memory.md](../memory.md#what-a-bundle-owns) and
[plugins.md](../plugins.md) and [bundles.md](../bundles.md). The managed memory index helpers live in
`lib/samagotchi/memory_index/`.

Three namespaces share the work. `BundleManifest` (`lib/samagotchi/bundle_manifest.rb`) is the `manifest.yml`
format. `InstalledBundles` (`lib/samagotchi/installed_bundles.rb` + `installed_bundles/`) is the read side of what is
installed: the records, their manifests, the walk, one bundle's folder and the shas its files are checked against;
the runtime (the plugin loader, guardrails, context providers, block renderers, session settings) reads bundles only
through it, and loading it loads nothing of `memory_bundle/` (`spec/samagotchi/installed_bundles_spec.rb`).
`MemoryBundle` is the install machinery (install, upgrade, merge, build, uninstall, status, listing), built on the
read side, never the reverse.

### Reload services

For a reload, the new eager services are started after the cache question and
before the atomic registry switch. The switch replaces the old services in
registration order; if a later step raises, the service list and the old
version are restored. Once the new load is recorded, the old services stop in
`plugin-stop:<bundle>` and the worker joins that thread for two seconds. A
slow stop is logged and remains joinable during Engine shutdown. Lazy services
are replaced without starting them.

Init tasks are swapped after services and before hooks. The old version's
pending tasks are dropped, running tasks are cancelled as replaced, and the
new version's setup tasks start after the switch; a task can inspect
`ctx.reload` to skip repeatable work.

## Where things live

```
<scope memories dir>/            MemoryPaths.scope_dir: system ~/.config/samagotchi/memories,
                                 project <system>/projects/<project key>
  *.md, index.md                 the bundle's memories, one managed index line each ("· from <bundle>")
<system memories>/.bundles/      MemoryPaths.bundles_dir
  <name>/manifest.json           the install record (Provenance#write, read as InstalledBundles::Record)
  <name>/manifest.yml            the bundle's own manifest as installed (Provenance#write's manifest_from:), its sha
                                 the record's manifest_sha; a dev install links it to the source (`InstalledBundles::Sha::DEV`)
  <name>/bases/                  each file's base for the next upgrade's 3-way merge: as installed, or the
                                 bundle's own text after a merge
  <name>/incoming/               the bundle's text for each file marked conflict, until the file settles (Provenance:
                                 #write, #refresh_marks, gone with #resolve_conflicts; #prune_incoming takes a settled file
                                 at any depth and the dirs it leaves empty; read by BundleCommand::Diff for `chi bundle diff`);
                                 nothing globs it for memories (Builder takes the scope dir's top level), and an uninstall's rm_rf sweeps it
  <name>/guardrails/ plugin/ scripts/
  <name>/hooks/                  an older chi's class-file hooks (none loads; the next install or upgrade removes it)
  .trash/<name>-<stamp>/         files an uninstall or upgrade took away, and copies of what an install
                                 overwrote (Trash), never deleted
```

## Components

| Piece | Role |
|---|---|
| `InstalledBundles` (`installed_bundles.rb`) | `.each(holding:, dir:)` (each installed bundle by name, its `Record`; one whose `manifest.json` doesn't read with `error` set, and with `holding:` only those with that key, or that dir when it doesn't read), `.claimants` (which bundles own a memory file), `.dir` (`MemoryPaths.bundles_dir`) |
| `InstalledBundles::Dir` (installed_bundles/dir.rb) | one bundle's `.bundles/<name>/` as the runtime reads it: `Dir.new(name:, dir:)`, `#record`, `#plugin_dir`, `#plugin_path`, `#scripts_dir`, `#guardrails_dir`, `#kept_manifest_path`, `#plugin_part_paths`, `#plugin_refusal(record)` (the whole plugin: the file's `file_refusal`, then each part's in load order, then `:parts_missing`, below; the loader, `Status.plugin_status` and `SessionConfig#unloadable` ask it), `#file_refusal(kind, file, recorded)` (the one "is this installed file as installed" check: `:plugin`, `:scripts`, `:guardrails`, one order (no sha recorded, missing, changed) and one wording, `bundle X's <folder>/<file> isn't recorded / is missing / differs from the installed one (reinstall the bundle)`, a `Refusal`). Its only state is the name and the folder; `Provenance` is one |
| `InstalledBundles::Standing`, `Refusal` (installed_bundles/standing.rb) | the usability verdict: `.standings(holding:, dir:)` (the walk, each bundle's `Standing`), `.standing(name, dir:)` (one record; a `manifest.json` that doesn't parse is `:unreadable`, in the walk's words), `Standing.of(name, record)`: `#refusal` is `:unreadable` (the record; `Standing.warn_unreadable` logs `bundle_unreadable` once per process per bundle and reason, whichever reader came across it, `.claimants` too) or `:too_new` (requires_chi), nil when chi may use it; none of the bundle's own files is hashed (a manifest cache miss hashes the kept `manifest.yml`, as `Manifest.of` does). A `Refusal` has `kind`, `text` and, for `:file_changed`, the `actual` and `expected` shas. Each reader keeps only its reaction (below) |
| `InstalledBundles::Sha` (installed_bundles/sha.rb) | the record's shas: `.recorded` (either format, `""` for none), `.of_file`, `DEV` (a dev install's `sha256:dev`), `.unchecked?`, `.matches?` |
| `BundleCommand` (`lib/samagotchi/bundle_command.rb`) | `chi bundle install/upgrade/uninstall/status/diff/list/build/trash/new/test/check/try` (`install --dev`: the Installer's `dev:`, links and `InstalledBundles::Sha::DEV`); runs the Installer, prints its summary, runs the conflict agent step; refuses a source already installed under another name (`installed_under_another_name?`: a git URL bundle recorded under its repo's name before the manifest named it). `upgrade` resolves its argument by `upgrade_source`: a git URL or an existing path, then a shipped name, then the bare name of an installed bundle — whose record's source it then uses (a git URL with its `#ref`, a dir or an archive that is still there), printed as `Upgrading NAME from SOURCE`; a dev record is refused with `Installer.dev_install_line`, a recorded source that is relative, empty or gone says so and asks for the path or URL of a copy (`Installer.source_gone_line`, the words `ManifestStanding` uses too). After an upgrade or uninstall that changed the bundle's plugin (or brought one in), one line names the sessions still running its old code (`LiveVersions.workers`, the ones whose worker takes a restart) and `chi sessions restart ID` for each: only the plugin stays in memory, since a bundle's rules reload by their stamp and its scripts run from the replaced files. |
| `BundleCommand::Check` (bundle_command/check.rb) | `chi bundle check [PATH] [--fix] [--set K=V]`: a bundle being written, checked as an install takes it (docs/cli.md lists the codes); parses the manifest from `Shas.parseable` (a placeholder sha is a `sha` finding, not a YAML error), reads the user's installed bundles only for `clash`, and installs and loads through `Testing::Install` in a `Testing::Sandbox` with `force: true`, the log's echoes swallowed |
| `BundleCommand::Try` (`bundle_command/try/`) | `chi bundle try PATH -p TEXT`: `Command` (its flags, help and checks) drives the rest and `Render` prints the trace; a filtered-config `Sandbox` (its folders a `SandboxLayout`, the layout `Testing::Sandbox` uses too) installs the tried bundle and shipped `guardrails` / `cost-cap` in a separate child, then `Run` starts one non-interactive chi process from its realpath work dir; `TraceReader` reads that session's analytics, cards (`Bridge::CardStore.saved`, as the web does) and session JSON by id (never `Session.list`), joining timing and tool args for text or experimental JSON output (a turn a `--timeout` interrupt cut keeps its calls like a Ctrl-C, the one cut short answered as interrupted, so its rows come from the saved calls too; `Run::Result#timed_out` becomes `timed_out`). `Sandbox#child_env` is a Hash, never an ENV mutation; it keeps ordinary user model settings and Keychain access while dropping the spawner's session/guardrail/worker markers (`ChildEnv`, the scrub a session's worker spawn uses too). Every dropped key is sent as nil, so the child really lacks it: a spawn env is merged onto the spawner's, so a key only deleted from the Hash is still inherited (`ChildEnv.spawn_env`). The child runs in its own process group: a `--timeout` sends it INT, then `ProcessGroup.stop` (the groups its processes started too); after any exit the group is signalled only while a straggler is still in it, never a reaped group. `Sandbox#stop_leftovers` (before the trace, and in `cleanup`) stops what left the child's tree, found by the sandbox's own records: a delegate's worker by its session's `owner.lock`, a task by its running `task.json` whose pid still leads its group. |
| `BundleCommand::RecordLines` (bundle_command/record_lines.rb) | what `chi bundle` says of one record: `#manifest_unreadable?` (a `manifest.json` that doesn't read refuses `status`, `diff`, `uninstall`, `upgrade` and `install` of that bundle in one line, exit 1, with the way out: delete the file and install again), status' manifest, dev and scope words |
| `BundleCommand::Diff` (bundle_command/diff.rb) | `chi bundle diff` and the upgrade agent's prompt: reads the old, current and saved incoming texts, renders real three-way diffs with optional Markdown headings (uncut for the command, capped for the agent), and reports clash headings without writing files |
| `BundleCommand::ApiCalls` (bundle_command/api_calls.rb) | what a plugin's source calls of the API, by Prism: `#findings` (a call or keyword the API's classes lack, `check`'s `api`), `#keywords` (the floor check's `call(keyword:)`). Its only list is `MEMBERS`, which object a member gives (`ctx.sessions` → `Plugin::Sessions`); a new such object joins it |
| `BundleCommand::PageText` (bundle_command/page_text.rb) | which pages ask chi for text of the sessions (`PageCalls#reads_text?`) and the line for it: an install's and an upgrade's (read from the installed scripts: an archive's own are gone by then), `Check`'s `text`, `chi update`'s row (`ShippedUpdate::Row#text_pages`). A hint, no gate |
| `BundleCommand::PageCalls` (bundle_command/page_calls.rb) | the same for a page script (`pages:`), an `ApiCalls` with other starting points: `page`, `param`, `runtime`, the `ui` of `page … do`, and a local set once with one of them, by Ruby's scopes. `#names` gives each call from the page (`page.runtime.sessions(days:)`), as `Plugin::Api::SINCE` lists them. Its `MEMBERS` also has the rows of what a read returns, for the API's checked-in list ([testing.md](../testing.md#the-plugin-api-list)) |
| `BundleCommand::Scaffold` (bundle_command/scaffold.rb) | `chi bundle new NAME`: the starting files (block-form `plugin:` entry, `requires_chi` at this chi, a kit test that passes as written); the manifest's shas are filled through `Shas.refresh` |
| `BundleCommand::TestRun` (bundle_command/test_run.rb) | `chi bundle test`: `RbConfig.ruby -I <chi's lib>` on `test/**/*_test.rb` (Minitest) or `spec/` (RSpec, as `rake bundles:specs`), under `Bundler.with_unbundled_env` when Bundler's runtime is loaded |
| `Shas` (shas.rb) | a manifest's `sha256:` lines (a plugin part's is a four-space `name.rb: sha256:<hex>` line under `plugin:` `parts:`, the file being the part's name in the bundle dir): `.refresh(dir[, text])` rewrites them line by line (the layout kept; a `files:` entry it can't place raises `Shas::Error`), `.stale` → `[Stale(file, old, new)]` (`old` `""` for a placeholder, nil for a plugin / script entry with no sha line), `.parseable` (a placeholder `sha256: sha256:` isn't YAML). Plain Ruby: `rake bundles:sha` / `bundles:check` (`script/release/release_tools.rb`) and `chi bundle check --fix` share it |
| `InstalledBundles::FileDigest` (installed_bundles/file_digest.rb) | the one digest of a file on disk: `.hex(path)` (its bytes, streamed; nil when the path isn't a file, a raise for one that can't be read), `.sha256(path)` = `"sha256:<hex>"`, nil with no file — the shape a record writes for a rule, plugin or script. `InstalledBundles::Sha.of_file`, `Merger.digest`, `Status.checksum`, `InstalledBundles::Record#source_sha`, `FileStanding.differs?` and the Installer's checksum verifiers all go through it; a digest of bytes already in memory (a merge's text, a memory's content that is also its base) stays with the code holding them |
| `SourceNormalizer` (source.rb) | source → local dir; a git/zip/tar extract is *owned* and removed after the install |
| `SourceIdentity` (source.rb) | what a source is, for comparing two installs of one name: `shipped:<dir>` (any gem or checkout), `git:<url>` (no `#ref`, trailing `/` or `.git`), `path:<realpath>`; nil when it can't place one |
| `PreparedSource` (source.rb) | one source normalized once (dir, owned, git commit): `BundleCommand` reads the bundle's name from its `manifest.yml` (the name for every kind of source, a git URL too) and hands it to the Installer (`prepared:`), so a source is cloned or extracted once per command |
| `MemoryFiles` | which top-level `*.md` files of a bundle are its memories (`.select`: the `files:` list, else all but README/LICENSE and the like), `.unshipped` (listed, not shipped) and `.symlinks` (skipped: a symlink is never a memory) |
| `BundleManifest` (`lib/samagotchi/bundle_manifest.rb`) | parses/validates `manifest.yml` (`name:` is the bundle's name and a directory under `.bundles/`, so a path such as `../x`, `a/b`, `.` or `..` is refused: `name: … is not a bundle name`; YAML that doesn't parse or isn't a mapping is a `ValidationError` too; files, plugin, scripts, needs, requires_chi, includes, context_providers, session_settings: the keys a session's `chi --set` may give, a list or a mapping of them to types (`SESSION_SETTING_TYPES`), recorded at install in `manifest.json` (`session_settings`, `session_setting_types`) for `SessionConfig` to check; settings: the keys config.yml's `bundles: <name>:` may have, the same shape, recorded as `settings` (nil when the manifest has none) and `setting_types` for `BundleSettingsCheck`, whose warnings the Engine holds for the first turn and `SessionConfig`'s refusals share the words of) and writes it (`BundleManifest.write`, for Builder). It ignores `requires_chi_next`, a shipped bundle's release-time marker (`script/release/release_tools.rb`, docs/releasing.md). `KEYS` is every top-level key it reads, so a key outside it is one this chi ignores: `#unknown_keys`, in the order the manifest lists them, said in `BundleManifest.unknown_key_line`'s words by the Installer and `chi bundle check`. `SINCE` is the first release that read each key or shape (taken from the tags), and `#floor_keys` names the ones this manifest uses — including the shapes only a newer chi reads (a `files:` mapping, a typed `session_settings:`/`settings:`) — for check's `requires-chi-floor`. A `hooks:` entry is `BundleManifest::HooksRetired` (a `ValidationError`; `WORDS` is the one wording of the retirement, `.for_key`, `.for_files`, `.files_in` a source's `hooks/*.rb`) on a strict read and ignored by `BundleManifest.tolerant` |
| `Installer` | one install/upgrade/dry run of one bundle (below) |
| `AssetInstaller` | the parts that live in `.bundles/<name>/`: guardrail rules, plugin, scripts (and `#retire_hooks`: an older chi's `hooks/` removed, below); returns `AssetInstaller::Installed` (the paths the record keeps). Each folder is one loop, `#install_set(kind_of_file, incoming)`: every file's `AssetState` (`AssetState.in`: the files there at any depth, the incoming and the recorded ones), its row in `FileActions`' `ASSET_INSTALL` or (an upgrade over a record) `ASSET_UPGRADE`, one `Installer::FileResult` per incoming file with the state and action (a dry run's word through `AssetInstaller::DRY_WORDS`, nothing written), a `save_first` file copied to the Installer's `Trash` first (`Trash#copy`, as `guardrails/x`, `plugin/x`, `scripts/sub/x`), then the folder replaced; the named-but-missing and symlink `InstallError`s come before it, the checksum warning after the write (a plugin or script, not a dev link). An older chi's `hooks/` keep `Trash#copy_edits` |
| `FileState` (file_state.rb) | one bundle memory as a command meets it, derived, never stored: `FileState.of(key, record:, provenance:, target_dir:, source_dir:, claimants:, shipped:)` reads the file (D), its base (B), the bundle's text (I) and the record's entry (R) once into `Digests` (`disk`, `base`, `incoming`, `recorded`, `marked_incoming`; `:unreadable` for a file it can't read) and names its `kind` and `mark` (`:none`, `:current`, `:legacy` = `InstalledBundles::Record.legacy_mark?`). With a source (install, upgrade, remerge, restore, a plan): `:new`, `:user_same`, `:user_file` (not the bundle's), `:missing`, `:level` (D == I), `:pristine`, `:edited`, `:diverged`, `:pristine_no_base`, `:edited_no_base`, `:dropped_pristine`, `:dropped_edited`, `:dropped_missing` (`shipped: false`: the bundle no longer ships the key), `:unreadable`; with `source_dir: nil` (status, uninstall, diff) only `:pristine`, `:edited`, `:pristine_no_base`, `:edited_no_base`, `:missing`, `:unreadable`. Edited or not is always `#edited?` = `!Provenance.unchanged?` (the one edited rule: the checksum first, then the base); the base then says what changed, and a base the checksum contradicts (equal to an edited file) is no base to merge from (`:edited_no_base`). `#source_moved?` (a mark that speaks of other text than the bundle ships: Remerge's first question), `#shared_with` (the other bundles listing it, `InstalledBundles.claimants` asked lazily, at most once: only a dropped file and an uninstall ask) |
| `AssetState` (asset_state.rb) | one rule, plugin or script of a bundle's own folder as a command meets it, derived, never stored: `AssetState.of(path, kind_of_file:, recorded:, incoming:)` → `state` (`:new`, `:unchanged` (the source's bytes, a dev link to them too), `:pristine`, `:edited`, `:linked` (a link to other bytes), `:dropped_pristine`, `:dropped_edited`, `:missing`; with no source, as uninstall and status read it, a file there is a `dropped_*` or `:linked`), `#edited?` (the asset rule: `Trash.edit?`, its bytes neither the recorded sha, none recorded counting as edited, nor the incoming file's; a link never), `#label` (`guardrails/x`, as the trash and the plan name it). `AssetState.in(dir, …)` is a folder's set. Read by `AssetInstaller`, `ShippedUpdate#trash_bound`, `Uninstaller#save_edits`, `Status.asset_states` and `chi bundle diff`; `asset_state_spec` checks it against the corpus's asset cases |
| `FileActions` (file_actions.rb) | what each command that acts does in each state: one table per command (`INSTALL`, `FORCE` = install and upgrade `--force`, `UPGRADE`, `REMERGE`, `RESTORE`, `UNINSTALL`), a cell keyed `[kind, mark]`, `[kind, :any]` or `[kind, :shared]`, its value an `Action` (`do`: `:write_incoming`, `:merge`, `:decide`, `:keep`, `:skip`, `:move_to_trash`, `:refuse`, `:restore`; `save_first`; `next_base`: `:on_disk`, `:incoming`, `:recorded`, `:none`; `word`, the report bucket; `record`: `:own`, `:keep_entry`, `:mark`, `:hold_mark`, `:clear_mark`, `:drop`, `:not_owned`). `.for(command, state)`. A `:decide` cell (`[:diverged, :any]`, the legacy guard's `[:pristine, :legacy]`) isn't a function of kind and mark: `Merger::Upgrade#decision` answers it with an `Outcome`, which `.decided(outcome, command)` turns into the action. A dry run reads its command's row and doesn't do it (`Installer::DRY_WORDS` gives its word). Assets have their own tables, `ASSET_INSTALL`, `ASSET_UPGRADE` (an upgrade lists a replaced rule as installed, the plugin and a script as updated: the one cell keyed by kind, `[state, kind_of_file]`) and `ASSET_UNINSTALL`, read with `.for_asset(command, asset)`; their `do` adds `:remove` (deleted, `save_first` copying an edit). A new kind or a new acting command adds a row in each table it reaches; `file_actions_spec` checks every cell against the bundle-state corpus |
| `Merger` | the upgrade's merge. `Merger::Upgrade` (provenance, target dir, source dir) is the one way to ask what an upgrade does to a file, nothing written: `#decision(key[, state])` → a `Decision` (the `FileState`, the UPGRADE action with a `:decide` cell answered, and the `Outcome`), `#outcome` its `Outcome` (`status`: `install`, `fast_forward`, `keep`, `noop`, `conflict`, `merged`; `base`: the next base, `Action#next_base`'s words), `#state`, `#forecast` (a `Forecast` of `merged` and `behind` in one pass), `#behind` (a `conflict` outcome as a `FileStanding::Behind`: why, and from `TextMerge.changed_sections` what it missed, nothing for an older mark, whose base may be the user's text), `#paths`, used by the Installer's merge and dry run, `Remerge`, `ShippedUpdate.plan` and `SystemBundle.sync(dry_run:)`. A `:decide` cell runs `.merge_outcome` (`TextMerge` where both sides changed, git once per call: `merged`, with its `TextMerge::Result` and the digest it read as the Outcome's `merge` and `current_sha`; `ALREADY_MERGED`, a `keep` with base `:incoming`, when the merge adds nothing; or `conflict` with that `merge`, whose `why` says why none was possible; no base: `TextMerge::NO_BASE`, a base the checksum contradicts: `FileStanding::LEGACY_BASE`). `.write_merged` puts a merge in place: the digest checked just before the rename (`AtomicFile.write`'s block), through a symlink, the mode kept, the old file in the `Trash`; false when a live `memory_write` got in. A mark from an older chi (`InstalledBundles::Record.legacy_mark?`: no `incoming_sha`, or `legacy_base`, which keeps that known once the digest is recorded, until the mark goes) may have the user's own text as its base, 0.149's doing, and a merge against it would undo that text with nothing to show, or a fast-forward replace all of it: the upgrade's `[:pristine, :legacy]` cell decides: `#decision` makes a fast-forward that takes a line out of the file, and `.merge_outcome` a merge that does, a `conflict` (`FileStanding::LEGACY_BASE`), on the Installer's and `Remerge`'s path alike, unless `ShippedHistory` proves the base is a version chi shipped. The price, with no such gem left or for a bundle chi doesn't ship: a real base looks the same, so such a file whose bundle rewords or removes a line it still holds stays behind until it is resolved by hand, with `--agent` or with `--force`; no retry fixes it. A fast-forward that goes ahead over a mark is a `save_first` cell (`Installer#save_first`): a file put back to its base under this chi's mark, or an older mark with a proved base or an update that only adds. `.markers?` (a file holding a merge's `<<<<<<<`/`>>>>>>>` lines; `=======` alone is a Markdown underline) |
| `ShippedHistory` | `.shipped?(bundle, file, path)`: whether those bytes are that file of that bundle (by manifest name, since a shipped dir can be renamed) in an installed `samagotchi-<version>` gem. Reads `<gem dir>/gems/` by hand, for `Gem.path` (set by a chi home's boot string) and the home's `gem_dirs` from home.json (a checkout or another Ruby runs on other gems), never `Gem::Specification`. Size, then bytes, then the manifest. Anything it can't read is no match, which keeps the guard. Asked only when `Merger`'s guard would otherwise fire: with 54 gems on the Studio a miss costs about 4 ms, a hit less |
| `TextMerge` | the text merge: `.merge(base:, ours:, theirs:)` → a `Result` (`status` `:clean` with `text`, `:conflict` with `hunks`, `:failed` with `why`). `git merge-file -p --diff3 --marker-size=20` on temp copies in a temp cwd, with every `GIT_*` that points at a repository or a config unset or at `/dev/null` (it can run inside another tool's hook). git isn't a runtime dependency: none on PATH, or macOS's `/usr/bin/git` with no developer tools behind it (`.apple_stub?`, by `xcode-select -p`; running it pops a dialog), is `:failed`. So is a git past `TIMEOUT` (10 s; its process group is killed: this runs under `SystemBundle`'s lock), and any doubt about the answer: `min(hunks, 127)` against the exit status, a status over 127, a NUL in a side, marker lines that don't pair up (a user's line equal to one), a line no input holds, or an empty answer to non-empty inputs. `Scan` reads the output: a hunk unions (ours, then the entries of theirs that ours lacks) only when the last heading before it, at level 1 or 2 and outside code fences, HTML comments and any hunk, is titled exactly `Changelog` or `Change log`, with nothing but list entries (an item and its indented lines) since that heading and no fence or comment open, and base, ours and theirs each hold only list entries, with every base entry still on both sides: both only added. Any other hunk is a real conflict, and markers never leave the module. An entry is an item and the lines indented deeper under it, nested items too, and the union compares whole entries. `.changed_sections(base, theirs, ours)`: the headings of the sections the bundle changed and the file hasn't got, and whether text under no heading did, which is what names a miss: a conflict's hunks can't, since the whole file stays and the one hunk may be a Changelog line beside a whole new section. `Hunk#heading` counts the places under no heading |
| `InstalledBundles::FileStanding` (installed_bundles/file_standing.rb) | the one owner of what chi says of an edited bundle file, used by every surface: `Behind` (`#state`, `#line`: `x.md stays behind 0.8.0: no merge possible (why); missed ## A, ## B, ## C and 2 more`, `would stay` in a dry run), `MergeNote`, `.merged_line`, `.no_merge` (for `LEGACY_BASE` it says chi can't tell whether the file holds edits), `.clauses` (a report's clauses for one bundle), `.behind_count`, `.stay_behind`, `.counts_sentence` (the push), `.still_behind`, `.text` (UTF-8, whatever a name or heading was tagged), `FORCE_TAKES`, `FORCE_MOVES`, `IN_THE_TRASH`. Behind means marked and bytes other than the mark's `incoming_sha` (`.behind?`, read by `InstalledBundles::Record#behind_files` and `Remerge` alike): a file brought level by hand isn't, a missing one is a missing file, and one that can't be read is. An older mark no retry has looked at reads `may be behind` (`Behind#unsure`, and the counts say so), and isn't behind at all when level with its recorded source on disk (`InstalledBundles::Record#behind_file?`). A new surface reads these and adds no wording |
| `Remerge` | the retry at the same version, memory files only, for a file marked `conflict` (its `FileState` and `REMERGE` row; a `:decide` cell through `Merger::Upgrade#decision`): `#run(dry_run:)` → a `Result` (`merged`, `settled`, `stamped`, `behind`, `warnings`, `trash_copy`). It merges what merges and settles those entries (`Provenance#resolve_conflicts`, the index line refreshed), checking a merged incoming file against the manifest's sha256, in a dry run too. It leaves `version`, `installed_at` and the assets alone: the Installer would `rm_rf` guardrails, plugin and scripts under live sessions. Every file it leaves is in `behind`, with why: one not shipped now (`MemoryFiles.select`) keeps its mark, base and text; one whose `incoming_sha` isn't the shipped text (a checkout at one VERSION) is left alone, no git runs, and it reads as its mark says; a mark with no digest (older chi) is tried as well, and a real conflict then records it (`Provenance#refresh_marks`, which writes only when the mark would read differently, so a conflict at each start writes nothing). A mark whose digest matches is tried on every run, since the file or git may have changed. `noop` and `keep` settle quietly; `fast_forward` waits for the next upgrade, reading as behind until then; `install` is a missing file, which isn't behind, and a warning says so. A file it can't read or replace stays as it is, saying why. Called from `ShippedUpdate.plan_row`/`apply` (`chi update`) and `SystemBundle.sync`'s equal-version branch, under its lock (each chi start and `chi update`); a bundle chi doesn't ship retries through `chi bundle upgrade`. No marks: nothing is read beyond the record. One marked file costs one git run per Engine start, about 12 ms on the Studio (0.1 ms with none) |
| `Provenance` | the `.bundles/<name>/` dir's write side (an `InstalledBundles::Dir`): `#write` the record + bases (its `files:` is the full list: a key left out is dropped, a nil value keeps the entry with no base; `marks:` are the files left behind, each a `FileStanding::Behind`, and `incoming_dir:` the bundle text each speaks of, recorded as `incoming_sha` and saved at `#incoming_path`; an older mark that stays keeps `legacy_base`), `#resolve_conflicts` (base to the incoming file, mark and its fields (`MARK_FIELDS`) and saved text gone; a file whose incoming copy is gone keeps both), `#refresh_marks` (what a retry found: why, missed, the digest and `legacy_base`, the saved text), `#note_merged` and `#clear_merge_notes(notes)` (`MERGE_NOTE_FIELDS`, kept through `#write`; the saved text is best effort, after the manifest, so it can't leave a plugin under the old record's sha; any other failure writing the record still can, until a retry), `#record` → `InstalledBundles::Record` (the Dir's). `#write(manifest_from: DIR)` keeps `DIR/manifest.yml` at `#kept_manifest_path` (written aside and renamed; for `dev:` a link to its realpath) and records `manifest_sha` (`FileDigest.sha256`, `InstalledBundles::Sha::DEV` for dev) and `installed_by` (this chi's VERSION); the Installer and `Profile.install` pass their source dir, and a write without it carries the existing record's two fields, the kept file left alone. The in-place edits (`#resolve_conflicts`, `#record_restored`, `#refresh_marks`, `#note_merged`, `#clear_merge_notes`) keep them. The record's mirror of the manifest keys (`requires_chi` … `setting_types`) is still written from the kwargs, exactly as before: an older chi sharing the memories dir (an old worker, chi web, gem or worktree) reads only the record, and without the mirror's `requires_chi` it would load a too-new bundle's plugin. A key a later manifest gains is never mirrored. Any chi without the kept manifest that rewrites a record drops `manifest_sha` and `installed_by` (it rebuilds the record from its own kwargs). `#adopt_manifest(dir, dry_run:)` heals such a record (`InstalledBundles::Record#manifest_unkept?`: no `manifest_sha`, or its file gone): when `dir` is the source of what's installed (its manifest names the bundle at the recorded version; each mirrored key, normalised as `#mirror_fields` records it (the one shape `#write` uses too), equals the record's, a key the record lacks being fine only when `BundleManifest::SINCE` has it, since an older chi couldn't have recorded it (a recorded hook doesn't count: retired); and every recorded plugin, hook, script, rule and unmarked memory sha is that of `dir`'s file; else the why names the key or file) it keeps `dir/manifest.yml` and records `manifest_sha`, nothing else (not `installed_at`, the mirror or `installed_by`); otherwise it returns why and writes nothing. Never for a dev record (its next `install --dev` links the file) |
| `InstalledBundles::Manifest` (installed_bundles/manifest.rb) | the one answer to "this installed bundle's manifest" (`InstalledBundles::Record#manifest`): requires_chi, trust_level, needs, the scripts' names, context providers, block renderers, pages (`pages:`, kept file only: never mirrored, so `[]` from the record), panels (`panels:`, `Panels::Panel`s, kept file only as pages), the terminal command (`command:`, kept file only), session settings and settings with their types, file descriptions, a profile's includes. Read from the kept `manifest.yml` (`origin: :kept`) when the record's `manifest_sha` is set and the file still has it (`InstalledBundles::Sha.matches?`, so a dev link is never checked), else from the record's `mirror` (`origin: :record`), in these cases: no kept file and no `manifest_sha` (a record from before chi kept it; no problem); no kept file, or something other than a file in its place, while `manifest_sha` is set (`:missing`); a kept file and no `manifest_sha` (a chi without the kept manifest rewrote the record: `problems["manifest.yml"] = :stale`); a kept file with another sha, or one that isn't a YAML mapping (`:edited`); the sha matches (`:kept`). `#standing` is that symbol, `#key_problems` the rest. The kept file is read by `BundleManifest.tolerant` key by key in a fixed order (its comment): a key that doesn't parse under this chi takes the mirror's value if that parses, else empty, with its message in `problems` (a reader that logged it logs that); `block_renderers` is checked against the record's scripts when the kept `scripts:` fails, and an older install's `hooks:` is ignored (no problem row). `description` and `unknown_keys` come only from a kept file; a profile's `includes` is always the record's (its members, identity). The value is deep-frozen, since callers share it. One process-wide cache (a Hash under a Mutex, cleared at `CACHE_LIMIT`) keyed by the record value and the kept file's stat (mtime, size, inode, device; a dev link's target): chi web asks per request, a worker at start and per `ContextProviders.resolve`. `#requires_chi_failure(version = VERSION)` is the one requires_chi gate; `#experimental?`, `#needs?`, `#context_providers?`, `#block_renderers?`, `#pages?`, `#panels?` |
| `ManifestStanding` (manifest_standing.rb) | the one owner of the words for an installed bundle's `manifest.yml` as `InstalledBundles::Manifest` read it: `.state` (`:kept`, `:legacy`, `:stale`, `:missing`, `:edited`), `.label` (`[kept]` / `[from the install record]`), `.line(bundle, refused:)` (the case and the command: `chi bundle upgrade NAME` (reads it again from a git URL, or a source that didn't match, with why), `chi update keeps it` while untried, the source is gone (`Installer.source_gone_line`), `chi bundle install --dev SOURCE` for a dev record; for a kept one, only the keys whose `BundleManifest::SINCE` floor is above the record's `installed_by`: newer than its installer), `.keep(bundle, source_dir:, dry_run:)` → `Outcome` (the record after, the line, `kept`): `Provenance#adopt_manifest` from `source_dir`, else from the recorded source (a dir; a zip/tar through `PreparedSource`, cleaned up; never a git clone). Read by `ShippedUpdate` (`Row#manifest`, the plan's dry `keep` and apply's), `UpdateCommand#external_rows` (a `kept its manifest` row, else a warn row, before the bundle's re-check, which then sees the kept file) and `chi bundle status NAME` (`BundleCommand#manifest_line`: `Manifest:`, the label, `.status_line`: for a record with a folder source (a bundle chi ships: this chi's shipped copy at the recorded version, which `chi update` reads), a dry `adopt_manifest` first, so the line says whether `chi update` keeps it or why not; an archive isn't extracted there, its line says `chi update tries to keep it`; a profile chi doesn't ship is never kept by `chi update`, so its line names `chi bundle upgrade NAME`) |
| `InstalledBundles::Record`, `BundleHook`, `PluginRef` (installed_bundles/record.rb, bundle_hook.rb, plugin_ref.rb) | value objects for the record; tolerant of older records (missing keys read as empty). `InstalledBundles::Record`'s members are identity and state (name, version, scope, source, `installed_at`, `source_commit`, files and their marks, hooks, guardrails, scripts and the plugin with their shas, a profile's `includes`, `dev`, `dir`, the kept manifest's `manifest_sha` and `installed_by`, nil on a record from before it was kept); the manifest keys it records sit in one `mirror` Hash (`MIRROR_KEYS`, frozen: a key a later manifest gains is never mirrored) that only `InstalledBundles::Manifest` reads, so manifest data is read through `#manifest`. `BundleHook` is an older record's hook entry: `.parse` and `#sha256` (what the retire, uninstall and the trash selection read) |
| `BlockRenderers` (`lib/samagotchi/block_renderers.rb`) | a manifest's `block_renderers:`: `.parse_list`, and what chi web asks without loading plugins: `.for_installed` (first bundle by name wins a language; a record with an error, an unmet `requires_chi` or a list that doesn't parse is skipped) and `.script_path` (`load` membership first, then `InstalledBundles::Sha.matches?`). `BundleManifest` checks each `load` is a `scripts:` key; the files are ordinary scripts everywhere else ([block-renderers.md](block-renderers.md)) |
| `BundleCommand::Run`, `Runtime` (bundle_command/run.rb, runtime.rb), `ThisChi` (this_chi.rb) | `chi bundle run NAME …` ([plugins.md](../plugins.md#a-terminal-command)): refuses a bundle that isn't installed or usable (`Standing#refusal`), whose kept manifest isn't as installed (`command:` is read from it only, never mirrored), that has no command, or with any script changed; then `load`s the script with a module as its wrap, as a page is, so only its top level has `runtime` and `args`. `ThisChi` is how to start this chi from outside a shell, `chi update`'s child too |
| `Panels` (`lib/samagotchi/panels.rb`) | a manifest's `panels:` (experimental): `.parse_list(raw, bundle:)` (the rules in [plugins.md](../plugins.md#panels); `BundleManifest#parse_panels` turns `Invalid` into a `ValidationError`, autoloaded only for a manifest with the key: the kit's file budget) and `.visible(panels, holds:)`, the one who-sees-what: a panel's `visible_to`, else `OWNER_ONLY` (`chi.owner_only`, a dotted name no role lists, so it fails closed and never raises); a `view:` panel is the owner's, and an older manifest's `participants` block (participants before 0.3.0) is refused in its own words (an installed one reads as no panels until `chi update`). chi web serves them through `Web::PluginPanelRows` over the usable installed bundles' `Manifest#panels` (`…/context`'s `panels` for the owner, a participant's show's `panels`); `chi bundle check` and the kit's `Bundle#panels(seen_by:)` ask the same function per role |
| `Builder` | `chi bundle build`: memories (+ the installed bundle's rules, plugin, scripts; never an older record's hooks) → zip/tar/dir |
| `Profile` | meta bundles (`includes:`): install the members, record which; `InstallResult#kept_own` names a new member's memory files the user already had, with other bytes (`kept_own_line`, printed by `chi bundle`, `chi update` and `chi bootstrap`); a dry run runs each member's Installer as a dry run too, so it names them as well |
| `SystemBundle`, `ShippedUpdate` | the built-in system bundle (`ensure!` at Engine start, `sync` in `chi update`) and `chi update`'s upgrade of shipped bundles; both drive the Installer with `upgrade: true` and `Remerge` at an equal version (`ShippedUpdate::Row`'s `:would_merge`, `:merged`; `SystemBundle::Result`'s `:merged`). `SystemBundle` also puts back a memory missing at an equal version, that file alone, with no Installer (`verify_files_present`, `Provenance#record_restored`), checked against the manifest's `files:` sha as an installed one is (`FileDigest.mismatch`). A sync's `Result#warnings` reach `chi update`'s row (`UpdateCommand#system_bundle_row`) and `chi bootstrap`'s line (`BootstrapCommand#system_bundle_line`); `ShippedUpdate.apply` puts an update's `Checksum mismatch` warnings in `Row#note`. `ensure!` echoes a merge in one line, in the row's words. That reaches a terminal launch; a worker has only its log (`Log.configure(stderr: false)`), so every merge leaves a note on the file's record (`Installer#note_merges`, a failed run's too, and `Remerge#note_merges`; `Provenance#note_merged`: version, time, trash dir). `chi bundle status` shows it, and `chi update` reads the notes before the run (`SystemBundle.merge_notes`, `ShippedUpdate::Row#earlier`), names them in the row and clears after it those exact ones and the notes of the files that run merged (a worker's meanwhile, on another file, stays), unless it was a dry run, the row failed or has no place for them (a skipped system row), or the run is unattended (`ChildEnv::UNATTENDED_UPDATE`, which `Web::UpdateOps` sets for `update.auto`, an env marker so a hand-over's exec keeps it and an older chi ignores it; `--json` alone says nothing, as a person or script may use it). `chi bundle upgrade` clears the notes of what it printed, and `--force` those of the files it replaced. `--json`'s `merged` is this run's, `earlier` the notes'. `ensure!` says what an upgrade left behind and nothing of a file already behind, which `Result#behind` still has for the row. A plan or sync that can't read a file is that bundle's failed row, in `Trash.failure_message`'s words (`ShippedUpdate.plan_row`, `SystemBundle.sync`). At an equal version both keep the shipped `manifest.yml` for a record an older chi wrote (`Provenance#adopt_manifest` from the shipped dir): `SystemBundle.sync` under its lock, not in a dry run (so at the first Engine start or `chi update` after the upgrade, once), and `ShippedUpdate.apply` for a row that ends `:up_to_date` or `:merged` (`#keep_manifest`, through `ManifestStanding.keep`: `Row#manifest` is its line, `would keep its manifest` from the plan's dry run, appended to the row's status); a bumped bundle gets it from its Installer. `ShippedUpdate::Row#replaced` is what the upgrade copies to the trash (`ShippedUpdate.trash_bound`: the edited `AssetState`s against the shipped source over the rules, plugin and scripts folders, and `Trash.edits` over an older record's `hooks/` (which `#retire_hooks` removes whole), no recorded sha counting as edited), the same rule and files as `AssetInstaller`'s copies. `ShippedUpdate.edited_executables` (`chi bundle check`'s "does chi load it?") stays sha-only, as `Status.plugin_status` does. `ShippedUpdate.external` is the rest: what `chi update` only checks |
| `RemoteTags` (remote_tags.rb) | whether the git address of a bundle chi didn't ship has a newer version tag, for `chi update`'s row ([docs/cli.md](../cli.md#updating)): `#newer(record)` → a `Newer` (`version`, `command`), `:unknown` (not reached, too slow) or nil. `git ls-remote` in a process group of its own, with no prompt, askpass or ssh, stopped at 5 s; one object is one run and holds its 10 s. Not part of `ShippedUpdate.plan`: `UpdateHint` calls that at an interactive start, which reads no network |
| `Pin` (pin.rb) | one exact version of a bundle in its own repo: `name`, `repo`, `tag`, `commit`, `digest` ([bundle-authoring-repo.md](../bundle-authoring-repo.md)). `.read(hash)` and `#to_h` with string keys; `.check_requires_chi(dir, version)` refuses `requires_chi_next` and a `requires_chi` that version doesn't meet. Every refusal, the two below too, is a `Pin::Error`. Only `script/release/bundle_lock.rb` calls the three (`rake bundles:pull` and `bundles:check`, [releasing.md](../releasing.md)); nothing in `lib/` does |
| `Pin::Files` (pin/files.rb) | which files of a folder are the bundle: `.split(dir)` → the bundle's paths and the left-out ones (dot paths; `MemoryFiles::REPO_META` but LICENSE, AGENTS, CLAUDE, a Gemfile and the like at the top); refuses links, special files, non-ASCII paths, `test/` and a `files:` name the folder lacks. `.digest(dir)` is the same for a checkout and for a copy of its files. A change of either rule breaks every pin: `files_spec` holds one digest |
| `Pin::Fetch` (pin/fetch.rb) | `.call(pin) { \|dir, left_out\| }`: a temp folder with exactly the pinned files, after the checks (commit, submodules and paths that differ only in case, file kinds, manifest, name, version, shas, digest); `.resolve(name:, repo:, tag:)` → a new `Pin` of what the tag gives now. Not `SourceNormalizer`'s clone, where the user's git config and `.gitattributes` change bytes and a branch wins over a tag of its name. Asks nothing (`GitEnv::NO_PROMPT`); no time limit |
| `InstalledCopy`, `BundleCommand::InstalledCheck` | `chi update`'s re-check of the bundles chi didn't ship ([docs/cli.md](../cli.md#updating)). `InstalledCopy` lays a record and its installed files out as a source folder (manifest.yml from `BundleManifest.write`, the files' own shas, memories from `bases/`; its `files:`, `plugin:` and `scripts:` are always what the record and the copy hold (no `hooks:`), so a memory the install left out or one with no base gives no `missing-file`, and every other key is the kept `manifest.yml`'s when `InstalledBundles::Manifest` read it, so the check sees its unknown keys, else the mirror's; a kept key that didn't parse keeps the value `InstalledBundles::Manifest` fell back to, since `InstalledCheck` already names its problem); `InstalledCheck` forks per bundle (a plugin's `exit` or hang is that bundle's row; stdio to /dev/null, so `--json` stays parseable; `TIMEOUT`, then KILL of its group) and runs `Check.new(dir, installed: true)` there, which leaves out what only suits a source tree. Its `boundary` finding is narrower there than in a source tree: `Testing::Boundary.gone?` calls a reference gone only when its constant doesn't resolve or the object has no method the name names, so a bundle reaching `Samagotchi::Log` gets no row. lib loads lazily, so when a name doesn't resolve `gone?` requires every file of this chi's library in that same child and asks again (about 0.2 s, only for a bundle that reaches into chi at all); anything it can't read — a `const_get`, a require of a file that is there — is taken as still there. The fork is the point: `Sandbox` swaps ENV and the plugin's code is arbitrary. `UpdateCommand#external_rows` makes the rows (`level`, never `failed`) and holds the check back while a newer gem is yet to take over (`@not_checked`), since a fork is this chi's code |
| `Uninstaller`, `Trash`, `Status`, `Listing` | remove (the bundle's own folder too: an edited file there is copied to the trash first, `Uninstaller#trash_copy_line`); keep removed files (`Trash#move`) and a copy of overwritten ones (`Trash#copy`, its `as:` keeping a subfolder); `Provenance.unchanged?` (the record's checksum, else the base; neither counts as edited) is the one edited rule, read by `prune_dropped_files`, the uninstall's refusal and `chi bundle status`'s `modified`; `chi bundle status` (per file, `behind`, `merge_note`, `unreadable`; per rule and script `Status.asset_states`: ok, `modified` = `AssetState#edited?`, missing; `issues=` counts behind, missing and unreadable files, a missing or edited rule (it doesn't load) and a missing script, not an edited memory or script); `chi bundle list` (`Installed#behind`) |
| `MemoryIndex::Updater`, `MemoryIndex::Sync` | the managed `index.md` lines (Installer; and the write/edit tools for memories) |
| `MemoryIndex::EntrySize` | one memory's size in tokens: `memory.entry_warn_tokens`' crossing note after a memory write, `chi self`'s `big memories` row |
| `MemoryIndex::Size` | one scope's memory index as the prompt carries it (tokens, lines, bytes): `memory.index_warn_tokens`' crossing note after a memory write, `chi self`'s summary, the prompt's figures (`SystemPrompt`) |
| `Placeholder` | `{{placeholder}}` patterns left in an installed memory, one line per file from `Installer#detect_placeholders`; a hint, never a gate |

A dev install (`chi bundle install --dev PATH`, `Installer#initialize(dev: true)`) links instead of copying:
`AssetInstaller#place` symlinks each rule file, plugin and script into `.bundles/<name>/` to its realpath in
the source (memories are still copied: their bases and the index are the install's), and the record gets `"dev": true`
(`InstalledBundles::Record#dev`, `source` the realpath) with `InstalledBundles::Sha::DEV` (`sha256:dev`, never a hex digest) in
place of every rule, plugin and script sha256. `InstalledBundles::Sha.matches?` / `.unchecked?` read it as "not
checked", which is how the readers below skip it for that bundle only. `Installer#refuse_dev_mismatch` keeps a dev
and a normal install from replacing each other (this is also why `chi bundle upgrade` refuses a dev bundle);
`Uninstaller` removes links with `rm_rf`/`rm_f`, which never follow them into the source.

Readers of the installed state ask one verdict and keep only their reaction. The verdict is
`InstalledBundles.standings` (the walk) or `.standing(name)` (one record): a `Standing` whose `refusal` is
`:unreadable` (the record doesn't read) or `:too_new` (requires_chi), then, for a file chi loads, runs, serves or
reads, `InstalledBundles::Dir#file_refusal(:plugin | :scripts | :guardrails, file, recorded)` (`:file_missing`,
`:file_unrecorded`, `:file_changed`; checked not recorded, then missing, then changed, for every kind).
What each does with a refusal stays its own:

| Reader | `:unreadable` | `:too_new` | a file's refusal |
|---|---|---|---|
| `Plugin::Loader.load_bundle` | a failure that fails closed (required) unless its kept `manifest.yml` reads and names no required plugin (`#unreadable_required?`) | a failure (required for a guardrail plugin) | a failure, the refusal's text |
| `GuardrailWiring#bundle_rules` | a required failure | `#too_new_bundle_rules` (the rules loaded before stay) | a required failure per rule file |
| `ContextProviders.resolve` / `.any?` | skipped | skipped, `providers_too_new` logged once (only when it declares providers) | n/a |
| `ContextProviders.command_for` | `Invalid` | `Invalid` | `Invalid`, per recorded script |
| `BlockRenderers.for_installed` / `.script_path` | lists none | skipped, `block_renderers_too_new` logged once (only when it declares renderers) | `Invalid` |
| `SessionConfig.availability` | left out | a note, plugin or not (`SessionConfig.unusable`) | a note |
| `BundleSettingsCheck.warnings` | skipped | one warning (`SessionConfig.unusable`), its keys unchecked | n/a |
| `BundleNeeds.entry_markers`, `MemoryCommand.entries` | skipped | still read (its memories are) | n/a |
| `MemoryBundle::Status.plugin_status` | n/a | `requires_failure` | `unrecorded`, `missing` or `modified` |

`InstalledBundles.claimants` skips an unreadable record off the record itself (`Record#error?`), so a claimant
check reads no manifest. Each skip is also logged once per process: an unreadable record by the verdict
(`bundle_unreadable`), a too-new bundle by the reader that skips it; every once-per-process log is a Set under a Mutex,
like `GuardrailWiring`'s kept-rules notice.
They read shas and state off the record, and
manifest data (requires_chi, needs, providers, renderers, pages, panels, settings) through `InstalledBundles::Record#manifest`
(`InstalledBundles::Manifest`: the kept `manifest.yml` when its sha holds, else the record's mirror), as do `SessionConfig`, `BundleSettingsCheck`, `BlockRenderers`, `Pages::Bundled`, `Status`, `BundleCommand`'s
status and diff, `Builder` and `InstalledCopy`. The one requires_chi gate is `InstalledBundles::Manifest#requires_chi_failure`, which the runtime readers reach through `Standing` (`:too_new`). `GuardrailWiring#rules_stamp` stats each bundle's
`manifest.yml` with its `manifest.json` and `guardrails/*`, so a changed requires_chi re-reads the rules. No reader
calls `BundleManifest.new` on a kept file: `BundleManifest.tolerant` through `InstalledBundles::Manifest` is the one read.
A guardrail plugin (`plugin:` `required: true`) is known from `InstalledBundles::Manifest#plugin_required` before
`Plugin::Loader.load_bundle` builds it: the install records the flag in the record's `plugin:` (`PluginRef#required`,
`Provenance#write`'s `plugin_required:`), and the kept manifest's flag is ORed with it, so a missing, edited or
unparsable kept manifest.yml never drops it (an older chi's `PluginRef` ignores the key):
its failure goes to the hook failures as required (`ExtensionLoad#load_plugins` passes them as `guardrail_failures:`),
where the gate denies every tool call; a `chi.on(on_error: :fail_closed)` hook is wrapped `Hooks.wrap(policy: :deny)`.
`Plugin::Loader.load_bundle` asks the verdict (`InstalledBundles::Standing`, then `Dir#plugin_refusal`) and reacts (`.namespace_for` is the bundle's
`Samagotchi::Bundles::<bundle>` module); the loading itself is `Plugin::Loader.register_file` (one
plugin: its `parts:` `module_eval`'d in order, each with its own path, then the file, into one fresh module; build,
`register`, `commit!`), which raises instead of logging: the bundle test kit
(`Samagotchi::Testing::Bundle`) loads a bundle's source through them, unchecked.
`load_bundle` reads every file of the plugin once (`Plugin::Source.read` over `Dir#plugin_files`: the parts, then
the file): those bytes are what `Dir#plugin_refusal(bundle, read: source)` checks (the same order and words as a
check of the disk, which `chi bundle status` and the session settings still make), what is hashed and what
`Loader.instantiate_source` evaluates, so a file changed between the check and the eval can't slip in. The code
hash (`Source#code_hash`) is one sha256 over a `<name> <sha256>` line per file in load order, the same rule for a
normal and a `--dev` install; the `plugin_loaded` log record carries it as `code_hash`. `Source.of_texts` takes
bytes a caller kept, with the path an error should name; `instantiate_source` is the evaluate step on its own.
Each load gets a fresh `PluginLoad<n>` module under the bundle's; a load that fails removes it again
(`Loader.remove_namespace`; `register_file` only removes one it made, never the test kit's).

What a load leaves for a later reload (`/reload NAME`, below). `load_bundle` calls `Registries#loaded`
with a `Plugin::LoadRecord` (its code hash, its `PluginLoad<n>` namespace, `Api#counts`, `guard`: `required: true`
or a fail-closed hook, the `Source` it evaluated and its `Plugin::Origin`: `:start`, `:installed`, `:dev` with the
linked folder, `:folder` for a trial), which the Engine's `Plugin::Runtime` keeps per bundle (`Engine#plugin_runtime.record`, below) beside the `Plugin::Registries`
it loaded into (`#plugin_registries`: its registries and the plugin host's contexts). A new version is built with
`Loader.build(…, reload: true)`: `Plugin::Api(reload: true)` lets a name its bundle holds now pass and commits
nothing; its staged entries (`#command_entries`, `#hook_entries`, `#tool_specs`, the same ones `#commit!`
registers) go to `Plugin::Swap.call`, which swaps each registry in one locked step: commands
(`Commands::Registry#swap_source`: copy-on-write, the new entries in the old ones' place, since lookup is first
match wins), tools (`Plugin::ToolSpec.swap`, `.apply` with an undo; then `Tools::Registry#refresh_index_loaded!`
points `Index#loaded` at the bundle's entries now, so no old Entry stays and a tool the new version added isn't
stranded), then prompt sections, toolkits, peers, services, init tasks, tool sources, judgments, audiences and hooks. Tool sources swap by
bundle in one copy-on-write index replacement; the new source receives the index's last declared facts, without
changing `find_tools`' description or its declared group names. The peer names from `Api#names` swap together through
`PeerRegistry#swap_bundle`, with `restore_bundle` as the undo; kept names remain declared throughout that step.
A raise at any step undoes the steps before it
(`restore_source`, the tools' undo, the old index, `restore_bundle`): every registry holds what it held, commands
in their old order. A put-back that raises is logged (`plugin_swap_undo_failed`), the rest still run, and the
step's own error is raised (`Swap.undo_all`). Hooks, commands, tools, annotations, prompt sections, toolkits, peers, services, init tasks and
tool sources, judgments and audiences swap. What follows a switch is the caller's (`Plugin::Reload`, below): remove the old namespace
(`Loader.remove_namespace(record.namespace)`), publish the tools, and drop the bundle's failure lines
(`HookRoutes#forget_bundle_failures`, `LoadFailures#forget(Loader.failure_label(…))`). The `chi.replace_tools` of
a switched-in version works (`Swap` runs `Api#check!` first and `#swapped_in!` last). Nothing else may keep a load's
objects: a lambda keeps the scope it was made in, so a lambda made where the load-time `ToolSurface` is in scope
keeps every entry registered at load (the tool index's lambdas are made apart for this reason). A spec switches a
plugin 50 times in an Engine and counts the old loads' classes (`reload_groundwork_spec.rb`). `Samagotchi::Testing::Install` is the
checked path in a sandbox: the Installer, then `ExtensionLoad` (config hooks, then `load_plugins`), returning the
Installer's warnings, this bundle's load failures and what it registered (`Install.registered`, an `Install::Registered` value, also the parity
spec's shape). A load failure carries `LoadFailures::Failure#location` (the first backtrace frame inside the
bundle, or a SyntaxError's own line), which `Install` maps from the installed copy (`.bundles/<name>/plugin/`)
back to the source dir.

**What runs: `Plugin::Runtime`** (`lib/samagotchi/plugin/runtime.rb`, `Engine#plugin_runtime`, made in
`load_plugins`; nil without plugins). It owns the facts of what runs in a worker: the `LoadRecord` per bundle
(`#record`, written by `#loaded`, which also keeps the version), a reload's pending load (`#pending`,
`#pending_load`), the `KeptVersions` (`#versions`) and the start lines (`#take_start_lines`, `#drop_start_line`,
`#start_text`). It holds no Proc into the Engine. `Plugin::Registries` keeps its four members (`loaded`,
`running`, `pending`, `versions`), given from the runtime: a reload's copy of the struct drops only `loaded`, and the
new version's `Api` keeps the copy for good, so its `running` and `versions` must stay. `#state` is the one read:
built at the ask, a frozen list of `Runtime::Row`s of plain data (never a namespace, class, record, source, Proc or
bytes), one per installed bundle with a plugin in `InstalledBundles.standings` order, then one per plugin that runs
but left the disk: `state` (`running`, `failed_to_load`, `not_loaded`), `code_hash` (the wire's `hash`, `#to_wire`),
`origin`, `since`, `registered`, `names` (plan C3: the `LoadRecord`'s `Api#names`, what the running version's
`register` staged, by name: frozen strings only, at most `Api::NAMES_MAX` 200 a kind; nil with no record or a record
without it), `guard`, `failure` (load or hook), `back`, `kept`, `left` (the start line's hash),
`installed` (the disk half, read first, outside the lock) and `reload` (`Plugin::ReloadCheck`, the question step 1
of a reload asks too; it also holds the one match for a plugin's start failure lines). Threads: `#switching` and
`#state` share one plain `Mutex`; `Plugin::Reload` runs its switch's fact changes inside it (the pending load, the
swap, the record, the old namespace removed, the failure lines and the start line forgotten) and publishes the tools after, outside.
Every other reader is lock-free (hooks' threads call `#runs?` during a switch; the Bridge's snapshot reads
`#start_text` with the event log held): nothing inside a switch may take the mutex again, nothing under it announces
an event or takes the event lock, and `#state` is never called with the event lock held (its callers: `/reload`, on
the worker loop outside it, and the Bridge's `GET /plugins` on a request thread, where `Bridge#dispatch` holds no lock).
Bare `/reload` builds a row (the installed hash, the reload check) per installed plugin. `#kept(bundle)` is the kept
versions of one bundle as plain frozen hashes (`hash`, `state` running/loaded/read, `failure`, `refused`, `asked`,
`dropped`, `origin`, `ran_at`; never bytes).

**The agent's read: `GET /plugins` and `chi self plugins`.** The Bridge's `GET /session/:id/plugins`
(`Bridge::PluginsRoute`, a `QUERY_HANDLERS` handler) answers `{v: 1, plugins: [Row#to_wire…]}` (`[]` without a
runtime), with `?bundle=NAME` also `versions: Runtime#kept(NAME)`. The sidecar names the feature `plugins`
(`WorkerLink::PLUGINS_FEATURE`). chi web has no route to it (participants and remote readers reach nothing new).
`chi self plugins [NAME]` (`SelfReport::Plugins`) runs in a session's `execute`: it resolves
`SAMAGOTCHI_PARENT_SESSION`'s worker (`WorkerLink.resolve`, read-only) and asks the route with a 2 s read limit, then
words the rows (the reasons for "can reload: no" are `ReloadCheck`'s kinds; the kinds' names are
`Plugin::ReloadWords::COUNT_WORDS`, shared with `/reload`; a `not_loaded` row with no `installed` is a test bundle
the agent's approved switch waits to load, `not loaded yet (a test bundle, not installed)`, and its `unknown` names
both roads through `ReloadWords.way`). `chi self plugins NAME` adds the row's `names` as one
line a kind (`tools: knowledge_search, knowledge_read`), the first 40 then `…and N more` counted from the list, under
`registered at load:` when the plugin has init tasks (an init task or `chi.replace_tools` may add tools later, which
neither the names nor the counts see); a row without `names` (an older worker's) gets none, and the list of all
plugins stays two lines a plugin. The names are as `Testing::Install.registered` names the kinds it has (commands as
`/name`, inits and the tool source by their labels), hooks by event (each once; how many is `registered`), services
(`bundle:name`) and judgments (`bundle.name`) by their registry names; the kinds' words are `ReloadWords::COUNT_WORDS`
(`init tasks:`, `tool sources:`; a key it has no words for as the key). Each name is valid UTF-8 (`Api#names` replaces
an invalid byte) and shown through `ShownText.escape` (control characters, format characters, line separators and
non-plain spaces escaped; plugin_reload's card path uses it too). It never guesses: no session (no id, `chi`, not an id),
an older worker (no `plugins` feature, not asked), a one-turn run (the session's lock held as `tui`) and a worker that
doesn't answer (any other outcome, a non-200, no reply) each print the plugins on disk and their own line. Plain
`chi self` adds a `plugins` row (`SelfReport.plugins_row`) only when that worker answers and a plugin runs another
version than the one on disk or failed. A child of `execute` asking its own worker while the turn runs was tried
in a real worker before the route was built: the Bridge answers in milliseconds (each connection has its own thread).

**Bundles on demand** (the user's side: [configuration.md](../configuration.md#bundles-on-demand)). `SessionBundles`
answers "is NAME out of this session?" for everyone: built from `Session#bundles_out` (`.of`), less the bundles that
are gone and those that must load (`.must_load`: `guard: true`, `required: true`, a manifest chi can't use or check, and
a text scan of the plugin's files, `ALWAYS_IN_CODE`, for a fail-closed hook, `chi.audience` and `chi.tool_source`; in
doubt a bundle loads). `InstalledBundles.standings` stays whole: installed is not the same as in this session.
- The list: `SessionSetup#bundles_out` is nil (`spawn_session` and the one-shot fill it from
  `SessionBundles.configured`) or a list, an empty one too (`.of` a session for a continue and a fork, `.requested` for
  `--bundle` and `--set`), which is kept.
- Who asks: `Plugin::Loader.load_installed(bundles:)`; `MutedMemories::Hidden`, the one list `SystemPrompt` and the tool
  host read, which looks the names up at each use, so a load shows them (the user's mutes stay `muted_memory_names`);
  `Plugin::Runtime#left_out?` for the words of `/reload`, `plugin_reload` and `chi self plugins`; the judgments' warning.
- The load: `Engine#reload_plugin` takes the name off and saves the session, whoever asked (`/bundle`:
  `OnDemandCommand` over `ReloadCommand`). A preloaded memory of the bundle, or a model note of it for the session's model, counts as a prompt text
  (`Plugin::Reload`'s `memory_texts:`), so it asks and the prompt is rebuilt; an index line alone waits for the next build.
- The stand-ins: `SessionCommandCatalog.register_out_bundles` registers a fallback with `Commands::Registry::Entry#out`
  for the bundle's name and its buttons' commands, before the plugins load. `Registry#listing` has them (`out`), no
  completion and no `/help` does. Their reply carries a `CacheConfirm::Confirm` whose line is `/bundle NAME`
  (`.load_offer`): the page's Load button and the terminal's prefill, sent as the person's own line, so the load still
  asks about the prompt cache. Every sender's `command_ran` has it; only the tab or terminal that typed the
  line uses it. Their words stay out of sight (`private_args`), as the bundle's own command may want.
- A toolkit: `spawn_session`'s `kit_bundles:` brings in the bundles the session's kit comes from, whether the kit was
  named or is config's. Only a delegate's parent knows them (`ToolkitBinding#kit_bundles`, its loaded plugins' kits). Any
  other new session on an out bundle's kit runs on `full`, with a warning that names the out bundles (`SessionBundles#hint`).

**`/reload NAME`** (hot reload; the user's words: [cli.md](../cli.md#session-commands)). `ReloadCommand` (the
words, the sender check, the question) over `Engine#reload_plugin`, which builds a `Plugin::Reload` with the Engine's
registries, its `Plugin::Runtime`, `@plugin_failures`, `HookRoutes` and the `bundles:` settings read at start. It runs on
the worker loop with no turn running: the catalog registers it `mid_turn: :queue`, and `SessionCommands#dispatch`
gives it both `confirm:` and `user_ui:` (a sender that isn't a person at a UI gets `ReloadCommand::REFUSED`, a card's or chi-ui button, a person's line
with no `confirm:`, `ReloadCommand::CARD_REFUSED`: a button would skip the question). Its
steps, each but the switch changing nothing: (1) what runs: an unknown bundle, no plugin, one installed since the
start (no record and no start failure line: plan J2 lets plain `/reload NAME`, the state's ask and a kept version's
`--back`/`--to` through, the question's apply line among them, with `Verdict#since`, which `Outcome#since` carries for
the words; `--from` stays `:not_at_start`) or removed since (below), the running version's kept counts out of scope
(`ReloadCheck::OUT_OF_SCOPE`, now empty), a guard (the record's `guard`, or the
installed manifest's `required: true`; a required plugin that failed at the start, whose line is in the guardrail
failures, is answered as one); (2) the verdict on bytes read once (`Standing#refusal`,
`Dir#plugin_refusal(read:)`, never into the Engine's failures: the old version keeps running), a `--dev` folder whose
manifest names a file the record doesn't (`Reload#dev_unlinked`: a dev install links each file once), the same code
hash; (3) `Loader.build(…, reload: true)` in a fresh namespace against a copy of the `Registries` whose `services`
(a throwaway `Plugin::Services`) and `judgments` (a throwaway `SystemOne::Judgments`) are separate from the live registries.
The judgment copy prevents the duplicate-name check from seeing the old version; asks use the Engine's registry via the context.
The `tools_changed` and `prompt_changed` stand-ins forward only after the
switch (the new `Api` keeps the copy for good; once live, its `services` is the Engine's, so a `chi.service` called
after `register` is stopped at shutdown), then the new counts, a fail-closed hook, the prompt texts (plan K1: each
staged section's block called once on the build's context, `PromptSections.strict`, `Api#prompt_section_entries`; a
raise of any class but a `SignalException`, a non-String or text over `MAX` refuses the version as `:failed`,
`prompt section NAME: why`; the running ones read by `PromptSections#peek`, which writes no last good text and no
warn, and counts a block that gives no text now with the text the last build kept for it (its last good text, else
its seed), so dropping a section the prompt still holds asks and rebuilds; `Reload::PromptChange.between` compares them, a running block that fails now counting as a change), and
`ToolSpec.differs?` (the swap's own rule, `ToolSpec.unchanged?`): a tool or prompt text change asks the command's
`ask` once (`Outcome#tools` and `#prompt`; CacheConfirm,
kind `:reload`, its line `/reload NAME --to <hash8> --yes` for every form: the asked bytes are kept, so Apply loads
exactly them; `--yes` is taken only with `--to`, and A2's `/reload NAME --yes [HASH]` is read as plain `/reload NAME`,
never skipping the question); a build thrown away
is `Api#abort!`ed and its namespace removed, also when the question or the comparison raises; (4) `Plugin::Swap`
(commands, tools, the tool index, prompt sections, toolkits, peers, services, init tasks, tool sources, judgments, audiences, hooks; each
step but the last with an undo; the sections step,
`PromptSections#swap_bundle`, drops the bundle's last good texts and warn marks, which `#restore_bundle` puts back,
and gives each new section the text read in step 3 as its `seed`, kept when its block later fails with no last good
text, so the old version's text never shows in the new one's place); (5) the record replaced, the old namespace
removed, the failure lines forgotten, then `Engine#after_plugin_switch` (the old version's staged `replace_tools` set
dropped, `ToolIndex#refresh!` only when a declared tool changed, `publish_tools!`, and in an `ensure` the prompts'
reset when a declared tool or a prompt text changed: `Reload#publish` passes `prompt_changed: true` only then, and
only a switch that stands reaches it; never with neither, since a reset reads AGENTS.md and the memory indexes again):
a raise there keeps the switch, and the answer says "reloaded" and what failed (`Outcome#trouble`).
After publishing, a switch with an old or new audience calls the worker's `audiences_changed` seam. The worker
replaces its Bridge registrations and detaches viewers without joining them; an error is logged and reported as
trouble, without undoing the Engine switch. With no worker the seam returns zero.
`PromptSections#evaluate` writes a last good text only for a section still registered (the same object), so a build
that ran across a swap writes nothing for the new version; every build runs on the worker loop today. A raise after
the swap stood (the record, a namespace, the forgotten lines) still runs the same after-steps as a switch that
stands (`Reload#after_swap_of`), then raises on. `Reload#after_swap` is the one list of after-steps for a switch, an
out and such a raise: the removed services stopped, `PluginTasks#replace` for the old init tasks, `#publish` (with the
new init tasks and `judgments_changed:`), the audiences swapped; each step rescued on its own (log
`plugin_reload_after_swap_failed`, its `Class: message` into `Outcome#trouble`), so the later ones still run. Before step 3, the running
load's `chi.on_reload` check receives a `ReloadChange` on a
`BackgroundThread` and has a fixed two-second join bound. `chi.no_reload` is
checked before the new version's question; a test load is still allowed to
go out. A replacement gets `ctx.reload` facts while its `register` runs.
The result names
`:commands` in `changed` when the listing differs (the worker's `command_ran` then carries `commands:`, which both UIs
take) and `:plugin_warnings` when a failure line went (`plugin_warning:`, which `Bridge::CardStore` keeps in place of
its kept `plugins` warnings: [bridge.md](bridge.md)). A plugin's own threads and kept objects are not seen; such a
plugin's old classes live until they end.

**The agent's `plugin_reload`** (plan D; the user's words: [cli.md](../cli.md#session-commands), the approval:
[guardrails.md](../guardrails.md#the-agents-plugin-switch-plugin-switch)). The tool (`Tools::PluginReload`, thin)
hands its arguments and the turn to `Plugin::AgentSwitch` (`ToolHost::Services#plugin_switch`, built by
`Engine#agent_switch`), which, on the turn thread: (1) refuses a participant's turn, a delegate session
(`Session#delegate?`) and a one-turn run; (2) parses the person's line (`ReloadCommand::Line`); (3) asks
`ReloadCheck` with the form the agent named and `kept:`, its refusals in `ReloadCommand#words`, the agent's words: only
`#words` sets `@agent`, so each form it may ask for is named as its call (`ReloadWords.way`: `/reload probe --out` ↔
`plugin_reload(bundle: "probe", out: true)`, `--list` ↔ `chi self plugins probe`) and a restart as the user's (a
since-bundle's `back`/`to` names `plugin_reload(bundle: NAME)`); a `Line` error about the path is
`AgentSwitch::FROM_ERRORS`' words about `from:`, any other `AgentSwitch::USAGE`; (4) gets the bytes: `from`/installed by `Plugin::Reload#read_version`
(read and kept, no build, no `KeptVersions#asked`), `back`/`to` from a kept version that `loaded?` (a prefix naming two
is refused); the card's reason adds, as a hint, the files a literal `require_relative` names
(`Loader::Source#relative_requires`, from a kept version's `#source` too; worded by `ReloadWords.helper_names`: the
names are the plugin's own text, so only a plain path of `[A-Za-z0-9_./-]` (at most 80) shows, `ShownText.escape`d,
anything else counts as "another file", at most 3 then "and N more"), which `ReloadCommand#helpers_line` says after
a switch too and `chi bundle check` warns of (`require-relative`); (5) holds that hash (`KeptVersions#hold`: `trim` and `#refused` skip held hashes, counted per hold) from
the read on, released in an `ensure` unless parked, and asks `GuardrailWiring#request_approval` directly (rule
`plugin-switch`, `fresh_ask`, scope once, `targets` the card's line); an Allow parks a `Runtime::Waiting` (inside
`switching`; a newer ask for the same bundle replaces it and releases its hold). The state row's `waiting` key shows
it. At the turn's end `Worker::PluginSwitchesPart` takes the waiting switches (dropped after a canceled or failed
turn, or a bundle installed or uninstalled meanwhile), runs each as `/reload NAME --to FULLHASH --yes` minted from
`switch:NAME` through `run_command_line(confirm: true, user_ui: true, asked_by: :agent)` (the only caller of those
overrides; `asked_by: :agent` writes no C2 note), and puts the answer in `WorkerSwitchWakes` (due?/take/absorb, as
`WorkerTaskWakes`): the wake note (fresh turn id, turn start) or a plain note for the next prompt. The answer (the
row's, a person's words: that run is not `#words`) gets `WorkerSwitchWakes::APPROVED` in the note only, which ends
with `ReloadWords::AGENT_ROAD` (the agent's own road after a person's `/reload` forms); the row never shows it.

The model is told (plan C2): `Engine#plugin_note` writes a context note from `plugins`
(`Plugin::ReloadWords::NOTE_SOURCE`) through `SessionInbox.write_note`, which the worker loop absorbs on its next
pass (`WorkerInbound#absorb_notes`, `Engine#add_context_note`): a tail message, the prompt's stable part unchanged.
Three callers: `Engine#announce_load_events!` with the worker's start line (outside the event lock, before the loop's first pass, so it is in the first turn's request), `ReloadCommand#switch` after a `:reloaded` outcome (the answer the person got and
`ReloadWords::SWITCH_NOTE`, or an out's `OUT_NOTE`, each ending with `AGENT_ROAD`; the answer itself is unchanged), and the `hook_failed:` lambda of `Registries` when `HookRoutes#plugin_hook_failed`
returns its line (the first of its label) and `ReloadWords.ways_back` gave it a sentence, which only a version this
worker switched to has (`HOOK_NOTE` after it). It writes only with a session id, under a worker (`interface ==
:worker`: a one-turn run has no loop to absorb it, and a later `--resume` would absorb a stale one) and once the
session has a model reply (`#history?`: a waiting note alone makes a session not empty,
`SessionManager.empty_session?`). On a hook's thread too: file I/O only, no runtime mutex, no event lock. It rescues
everything and logs `plugin_note_failed`, so neither the switch nor the hook breaks. A note still waiting at a
continue moves with the other waiting notes (`NoteMove.move`), but the next worker drops it: `WorkerInbound#absorb_notes` drops every `plugins` note written before that worker started (the note file's name holds its writer's time to the nanosecond; `plugin_notes_dropped`), since a trial ends with its worker, and of a batch's switch notes keeps only each bundle's newest (`ReloadWords.switch_note_bundle`, `plugin_switch_notes_merged`). `Objectives::NOT_OUTSIDE` holds the source, so the objectives audit asks nothing about such a note.

The versions an Engine read (hot reload B: the forms below load and list them).
`Plugin::KeptVersions` (`Plugin::Runtime#versions`) keeps, per bundle, each version by its code hash, in the worker's
memory only: plain data (`KeptVersion`: its origin, its files as `KeptFile`s with their raw bytes and the path to
show, and three separate facts: `ran`/`ran_at`, the last time it became the running version; `failure`, a
`HookFailure` of strings; `asked`, the last question about a tool change for the bundle is about it, display only,
cleared by a newer question or a switch of the bundle (a question nobody answers gives no signal); a refused one has
none of them, only `refused`, and no bytes; reading its bytes again clears `refused` until its next outcome). A
refusal's why and a failure's hook and error are kept to `KeptVersions::TEXT` (500) characters: a line stays after
its bytes drop. Never the namespace or an object of the plugin, so keeping a version keeps no class
(`reload_groundwork_spec.rb` switches 50 times, half the bytes again). The same bytes are kept once. The Engine's
`Registries#loaded` hands each `LoadRecord` to `#ran` (through `Plugin::Runtime#loaded`, which logs a raise
as `plugin_version_keep_failed`: it runs after a reload's point of no return) (the first one of the start is the start version, `#start_version`); `Reload`
keeps the bytes before it evaluates them (read → hash → keep → evaluate) and notes a refused or asked version.
`#list` goes by `ran` (the newest first, then the versions that never loaded). `#last_good` (what `--back` loads) is the version that ran most recently other than the running one, loaded, holding
its bytes, not marked failed. The cap: the start version, the running one and `#last_good` always keep their bytes;
of the others the 20 that ran, were asked about or were read most recently (`KEEP`; a read counts, else old bytes
read again would be dropped by the trim inside `#keep` at once, and a question's `--to HASH --yes` would name a
dropped version); an older one drops its bytes and stays
listed (`#dropped?`). Of the versions holding no bytes (dropped or refused), the 50 newest by their last run,
question or read stay listed (`LISTED`); older ones are forgotten, so the list and the answers that carry it stay
bounded (a forgotten version read again is a new one, with no failed mark). `KeptVersion#source` loads a version again through `Source.of_texts` from its raw bytes, so it
hashes the same with an internal encoding set (`SourceFile#raw`).

A load that no longer runs. Each `Plugin::Api` knows its load (`code_hash:`, `namespace:` from `Loader.build`);
`Api#runs?` asks `Registries#running` (`Plugin::Runtime#runs?`, `LoadRecord#load?`): the load no longer
runs only when the bundle has a running record whose namespace is another one and that is not the pending one, so
it is one test per load, not per hash (a hash loaded again is a new load). No record runs: the test kit's
`register_file` never makes one. The pending one: a failed switch must change nothing, so the record comes after
`Swap.call`; `Reload#switch` sets the new namespace as the bundle's pending one (`Registries#pending`) just before
`Swap.call` and clears it on a rollback and once the record is written, so the new load runs in between too (its
hook failure there shows its line; its `chi.replace_tools` stages). A hook
failure first marks its own version (`KeptVersions#failed`, once); a load that runs then tells
`HookRoutes#plugin_hook_failed` as before, while one that no longer runs (a hook fire under way at the switch
finishes on the old version: the hook list was read before it; a thread of the plugin's own) writes
`plugin_hook_failed_retired` and shows no line, so it neither reads as the running version's failure nor takes that
hook's shown-once slot. `chi.replace_tools` from such a load is dropped with `plugin_replace_tools_retired` (its set
would land over the new version's tools; `Engine#after_plugin_switch` still drops a set staged before the switch).
A prompt section's later failure takes the same road (plan K1b): `PromptSections::Section#version` is its load's code
hash (`Api#commit!`, `#prompt_section_entries` → `#swap_bundle`); `PromptSections`' `failed:` callable runs when
`#keep_last_good` writes its warn for a section still registered (once per section, session and problem), with the
lock free, a raise in it logged (`prompt_section_failed_tell_failed`). `Engine#prompt_section_failed` marks the
version (`KeptVersions#failed`, label `prompt section NAME (bundle B)`), tells `HookRoutes#plugin_hook_failed` with
effect `:section` and the ways back, and writes the plugins note with `ReloadWords::HOOK_NOTE` when there is one; the
note is a file the worker loop absorbs between turns, so the request being built doesn't change.
`#forget_bundle_failures` drops a label ending in `(bundle B)` as one holding `(bundle B) `. `Reload#build_and_switch`
marks a kept version that ran (`KeptVersion#loaded?`) and is refused now because a section does not read (label
`prompt section NAME`), so the next `--back` skips it; one that never ran is only refused. No wire change: the mark is
`failure: {kind: "hook", hook:, error:}`, its label a section's.

A bundle source folder's plugin files are read through `MemoryBundle::SourceFiles` (`plugin_entries`: the plugin
file, then the parts are checked, then listed in load order for `Source.read`; `linked?`): the install
(`AssetInstaller`, which raises its `Refused` as `InstallError`) and a plugin trial refuse a missing file, a link or
a file resolving outside the folder in the same words; a link's refusal is marked `Refused#linked`, and each reader
adds its own ending (the install's "(not installed)", a trial's "(not tried)").

**B's forms** (the user's words: [cli.md](../cli.md#session-commands)). `ReloadCommand::Line.parse` reads the line:
a path (after `--from` or `--save`) is the rest of the raw line, taken before anything is split and never through
`CacheConfirm.split`; one with a control character, or with ` --` in it (a flag typed after the path), is refused;
`Line.expand` makes it full (`~`, `~/…`; a relative one from `session.working_directory`, refused when that folder is
gone, never the process's own folder). The sender gate (`user_ui`, `confirm`) comes before any form reads a folder.
`Plugin::Reload#call(bundle, ask:, from:, back:, to:)` keeps steps 3 to 5; the bytes come from step 2. For the
installed and the `from:` forms, the public `Plugin::Reload#read_version(bundle, from: nil)` (plan D0) takes step 1
and step 2 — the ReloadCheck, then the bytes read once and kept (`KeptVersions#keep`), with no build; before the
build there are only safe YAML reads, `File.binread` and hashing (no `require`, `load` or eval). It reads the installed
copy (or a --dev install's linked folder) or a trial folder (`Plugin::TrialFolder.read`: the folder and its
`manifest.yml` read with `BundleManifest.tolerant`, a problem in `name`, `plugin` or `requires_chi` refusing; the
name must be NAME; the installed place itself is refused, so a `--dev` install's linked folder passes; `plugin:`;
`required: true` in the folder is a guard; `requires_chi`; only then `SourceFiles.plugin_entries` and `Source.read`;
the other top-level keys that differ from the kept `manifest.yml` are named in the answer, `Outcome#differs`). It
answers an `Outcome` (a refusal, or `:same`, which is an answer and not a refusal) or everything `#call` uses after
the read (`Read`: standing, running, source, origin, differs, start_failures, since). `back:` and `to:` stay on
`read_kept` (`KeptVersions#last_good` for `--back`, `#matching` for `--to`: none, several, refused or dropped is an
`Outcome` `:no_match`, no good earlier one `:no_back`; the version's `#source` from its kept bytes, no folder read).
The same hash as running is `:same` for every form. The bytes are kept before the build (`KeptVersions#keep`, with
`Origin` `:folder` and the path for a trial, the kept version's own origin for `--back`/`--to`). A build error
names the installed copy's file by its name and any other by its full path (a trial's folder, a dev link's target).
The answer (`ReloadCommand`) says where the version came from (`Plugin::ReloadWords.origin_words`) and what ran before.
`ReloadCommand::Lists` is bare `/reload` (`Plugin::Runtime#state`'s rows of the installed bundles: the running hash, its
kept origin, the installed hash read now when it differs, a failed mark) and `NAME --list` (`KeptVersions#list`).
`ReloadCommand::Save` writes a kept version's `KeptFile` raw bytes (`File.binwrite`) and `reload-version.txt` into a
new DIR: DIR empty or missing with its parent there, not under `Guardrails::ChiDirs.self_protect` (a worker's own
write passes no guard), every name matching `BundleManifest::PLUGIN_FILE` (a start version's names come from the
record, unchecked) before anything is written; no `manifest.yml`.

**A test bundle** (plan J1; the user's words: [cli.md](../cli.md#session-commands)): a name with no standing on
disk (`InstalledBundles.standing` nil). Step 1 (`ReloadCheck.call(…, form:, kept:)`, `#not_on_disk`): chi's own
names come first for every name (`Loader::RESERVED_NAMES`, `core` and `index` = `Tools::ToolIndex::SOURCE`: refused
before a folder byte is read; the loader refuses such a bundle at a start, `plugin not loaded: NAME is one of chi's
own names`, and `Loader.build` raises, so no reload or test kit loads one); a required plugin's start failure is a
guard; nothing runs: `from:` goes on, `back:`/`to:` when the worker kept a version, else `:unknown`; the running
record's origin is `:folder` (a test load, or a trial whose bundle was uninstalled since): the scope and guard checks
on it, then every form but plain `/reload NAME` goes on; any other origin (a plugin from the start or an install,
uninstalled since: `ReloadCheck#uninstalled`, plan J2): `out:` goes on when it is in the first scope and not a guard,
every other form is `:removed` with `detail` `:out` (the answer names `--out`), or `:guard`/the counts' keys when it
stays until a restart. For a bundle with a standing, `out:` is `:out_installed`. `Runtime#state`'s `reload` asks with
no form, so a test bundle's row and an installed-since one say `{can: true}`, and an uninstalled-since one that only
`--out` reaches `{can: false, why: "out_only"}` (`chi self plugins` words it). `Reload#call`, `#read_folder`, `#build_and_switch`, `#failed` and
`TrialFolder.read` take a nil record (no installed copy to tell apart; `differs` names every key the manifest has that
is not loaded). A test bundle's build is refused (`:failed`, `command /share is already registered (core)`) when a
command takes a name in `Commands::Registry#fallback_names` (core's fallbacks, kept after a bundle took one's place):
it never stands in for a bundle that isn't installed. The rule is for a load from a folder: a start version of a
bundle uninstalled since, back with `--back` after an out, takes its own name again. Any swap puts back a core fallback whose name no command holds
any more (`Commands::Registry#with_fallbacks`: a later version without `/share`, an out, `--back` to a start version
without it), and the swap's undo takes it away again. **`--out`** (`Line` form `:out`, `--out --yes`;
`Reload#take_out`): the question when it holds
a tool or a prompt section with text now (`#peek`; `ask.call(nil)`: `ReloadCommand#ask`'s out line, apply `/reload NAME --out --yes`); `Swap.out` (the same
steps with an empty new side, prompt sections among them, the same undo); inside `runtime.switching`: `Runtime#unloaded` (the record goes, and
an out mark that only `#runs?` reads: no load of the bundle runs, but a pending one, until `#loaded` clears it; so a
late hook of the load that left shows no line and its `replace_tools` stages nothing; a late failure still marks its
kept version), `KeptVersions#out` (no version runs: `#last_good` is the one that left, the cap keeps its bytes), the
namespace removed, its hook failure lines and start line forgotten; then `after_switch`. Outcome `:out`;
`Engine#reload_plugin` drops the name from the trial file; `ReloadCommand#switch` writes the note with
`ReloadWords::OUT_NOTE`, which `switch_note_bundle` reads as a switch too. What an out does not stop: a thread
the plugin started itself (in `register`, or later from a command or a hook) can still call `ctx.notify`, `ctx.steer`
or `ctx.chips`, and a server, a child process or a timer such a thread started keeps running until the worker leaves
(a `chi.service` does not: `Reload#after_swap` stops the removed ones). The same holds for a version
a reload switched away. The words: `origin_words(…, installed:
false)` is "a test bundle from PATH"; bare `/reload` lists a running row that is not installed and can reload with
`(not installed)` (a plugin from the start that left the disk is listed `(uninstalled since; --out takes it out)` when `--out` reaches
it, plan J2, else unlisted); `ways_back` offers `--out` in place
of "the installed one"; `StartLines.note` lists a name that is not installed when noted under the file's `"tests"`
(written only when it names one; an older chi's file has none), and `StartLines.take_left` gives such a name the fixed
line `NAME (a test bundle, HASH) ran until its worker left; it is not loaded now`, and any other name that is not
installed now (a trial whose bundle was uninstalled before its worker left) `NAME ran another version (HASH) until its
worker left; it was uninstalled since and is not loaded now`. The file keeps at most 20 such names
(`StartLines::MAX_TEST_NAMES`, the newest; a trial moves to the end): `note` and `take_left` drop the oldest, with one
`plugin_trials_capped` log line.

The ways back. `Api#hook_failed` passes `first_of: <bundle>` when `KeptVersions#failed` marked the version just now
(its first failure), and the Engine's `hook_failed` callable gives `HookRoutes#plugin_hook_failed` an `also:`
sentence from `Plugin::ReloadWords.ways_back`: `--back`'s version when there is one, and the installed one when the
running version's origin is `:folder` and a start version exists (the installed one loaded at this worker's start).
Nothing when there is nowhere to go, so a session that never reloaded sees the old line.

The start line. `Plugin::StartLines` keeps `plugin_trials.json` in the session's folder: `Engine#reload_plugin`
notes each `:reloaded` switch (`trial:` for `--from`, `--back` and `--to`, which the bundle's hash replaces, unless
the hash is the installed one as it is now (`StartLines.trial?`, which reads the installed files; the version this
worker started on counts as another once the install moved on, a `--dev` folder edited since): that, and a plain
`/reload NAME`, drop the bundle), and removes the file when it names none; a write that fails is logged
(`plugin_trials_write_failed`: it runs after the point of no return). `Engine#announce_load_events!` (the worker's
start, after the plugins' load warning) takes it (`StartLines.take_left`: a bundle name (an installed bundle with a
plugin, else the test bundle's line) and a hex hash only, so a file edited by hand shows no path or command; nothing for the very hash this
worker loaded), removes it, keeps the lines (`Plugin::Runtime#take_start_lines`) and announces them as one `guardrail_warning`
labelled `plugins`, which `Bridge::CardStore` keeps for UIs that join later. They are part of `Engine#plugin_warning`
(`Plugin::Runtime#start_text`, beside the load failures and the hook failure lines), which the restate rebuilds the kept
card from; the bundle's first `:reloaded` switch drops its line inside `Reload`'s switch and sets `warnings_changed`, so the switch names
`plugin_warnings` when any of the bundle's standing lines (load failure, hook failure lines, start line) went; a
`:same` answer and another bundle's switch keep it. A one-shot run never calls `announce_load_events!` and says no
start line. A continue copies the file (`SessionContinue` `:plugin_trials`; `SessionStores` row).

Plugin parts (`plugin:` `parts:`, docs/plugins.md "A plugin in several files"). `BundleManifest#plugin_files` is the
one ordered list (parts as listed, then the file; nothing sorts it: not the parser, `Provenance#write` or the
builder). The record keeps them under its plugin, `{"file": …, "sha256": …, "parts": {"client.rb": "sha256:…"}}`
(`PluginRef#parts`, `{}` without; `Record#plugin_shas` has every file, so `AssetInstaller`, the `Uninstaller` and
`ShippedUpdate#trash_bound` treat parts as recorded files), each with a base at `bases/plugin/<part>`.
`BundleManifest::SINCE` has `"plugin.parts"` (0.183.0). What other chis do:
- The previous release ignores `parts:` in a manifest and in a record. It installs a too-new plugin with only a
  warning, copying the plugin file alone; after `chi update` this chi refuses that record: `Dir#plugin_refusal`'s
  `:parts_missing` (`bundle X's plugin parts aren't installed (reinstall the bundle)`, status `[parts missing]`), read
  from `InstalledBundles::Manifest#plugin_parts` (the kept manifest's part names, the record's when it isn't read: no
  kept file, or an edited one, is no refusal of this kind).
- On its own uninstall or upgrade of a record with parts, the parts in `plugin/` are files its record doesn't name:
  `AssetState.in` lists every file in the folder, so they count as edited, get a copy in the trash, and go with the
  folder. Harmless.
- This chi reads an older record with no `parts` key as no parts: nothing to migrate.

Class-file hooks (retired). A record an older chi installed may still have a `hooks` map and `hooks/*.rb`
(`InstalledBundles::Record#hooks`). Nothing loads them, and nothing announces them any more (the first turn, `chi bundle
status` and `chi update` did from 0.158 to 0.166). A source with
hooks is refused before its manifest is read (`BundleManifest::HooksRetired.refuse_source_files`, then `BundleManifest.read`),
strict or not, a dry run too; `ShippedUpdate`'s plan skips one the same way. Over such a record,
after the plugin and scripts (so a refused install leaves them), `AssetInstaller#retire_hooks` copies every edited or
unknown file under `hooks/` to the trash
(`Trash#copy_edits` with the recorded shas; a dev link never), removes the dir and records each as `:removed` (a dry
run's `:would_remove`) with the `AssetInstaller::RETIRED` note, which `#summary` lists on a line of
its own; `ShippedUpdate#trash_bound` names the same files (`Trash.edits` over `hooks/`). `Provenance#write` records
`"hooks" => {}` and deletes the old hook bases. An older chi reading such a record sees a bundle with no hooks.

Records from older chi. A record written before the kept manifest (**legacy**: no `manifest.yml`, no
`manifest_sha`), or rewritten since by such a chi (**stale**: a kept file, no `manifest_sha`; its file may be an
earlier version's), or whose kept file is gone (**missing**) reads the record's mirror: exactly what that install
recorded, so nothing breaks, and a key the installing chi didn't know stays unread. The mirror stays written because
those older chis (an old worker, an old chi web, an old gem, another worktree or chi home) keep reading and writing
`.bundles/` with no time limit; without its `requires_chi` they would load a too-new bundle. The gap closes where chi
has the bundle's own manifest at the recorded version (`Provenance#adopt_manifest`): `SystemBundle.sync` and
`ShippedUpdate.apply` from the shipped dir, `chi update` from an external record's folder or archive
(`ManifestStanding.keep`). A git source is never cloned for it; `chi bundle upgrade NAME` reads it again.
`ManifestStanding` says which case a record is in, and the command, for `chi update` and `chi bundle status NAME`.

## Installer#run, in order

The order matters: warnings print in it. Before the first write, `AssetInstaller#check_named_files` raises `InstallError`
for a plugin or script the manifest names but the bundle lacks (or ships as a link): nothing is written then. With
`refuse_mismatch: true` (only `BundleCommand#installer_for` passes it), `Installer#refuse_memory_mismatches` and
`AssetInstaller#check_named_checksums` raise the same way for a memory, plugin or script whose bytes disagree with the
sha its manifest declares -- `--force` skips the check, a dev install follows its own tree, and a non-strict run has no
shas to trust; `chi update`, `SystemBundle` and a profile pass nothing and keep the post-write warning.

1. `load_source`: normalize (or take the `PreparedSource` `BundleCommand` passed as `prepared:`), read `manifest.yml` (strict: a missing/invalid one raises; non-strict: a warning). Then `refuse_too_new`: a bundle whose `requires_chi` this chi doesn't meet raises `InstallError` unless `force` — nothing is written, dry run included (docs/plugins.md, "Loading, and when it fails").
2. `resolve_target`: scope = CLI > manifest > `system`; then `check_source` against the existing record
   (`SourceIdentity`, source.rb): a name differing from an installed one only in case raises (`force` too); a
   shipped name (any case) from a source that isn't a dir in the Installer's `shipped_dir:` (default `SHIPPED_DIR`;
   ShippedUpdate, Profile and SystemBundle pass theirs) raises unless `force` (a recorded source is matched by the
   `SHIPPED_SOURCE` path pattern instead, for older gems); a plain install
   over a record from another source raises (`force` too); an upgrade may switch sources and sets
   `#source_change` (the summary's first line, `Source changes: old → new`). A source `SourceIdentity` can't place
   (an older record's relative path) never refuses.
3. `install_memories`, per memory (`MemoryFiles.select`: a non-empty `files:` list, else every top-level `*.md` but
   README, CHANGELOG, LICENSE and the like; a listed name not shipped warns; a symlink is skipped with a warning): each file's `FileState` and its row in `FileActions`' `FORCE`, `UPGRADE` or `INSTALL` table (`#memory_command`) say what happens, done by `#write_memory`: an upgrade 3-way merges the files the bundle owns (a `:decide` cell through `Merger::Upgrade#decision`: a clean text merge replaces the file through `Merger.write_merged`, and a real conflict, no git or no base leaves it untouched, `note_conflict`, in `#behind`; a fast-forward over an entry this chi marked `conflict`, a file put back by hand, is a `save_first` cell: a copy in the trash first, `#save_first`), a dry run only
   reads the row (`preview_memory`, `would_merge` for a merge, git running on temp copies), a plain install writes new files, takes the new text of an owned file never edited (`#edited?` false, unmarked: D4, an `Updated` as an upgrade's fast-forward) and skips the others, and `--force` overwrites, a file that
   differs copied to the trash first (`Trash#copy`, said by `#trash_copy_line`; a profile's in `InstallResult#trash_copies`). A
   same-name file the bundle didn't write is the user's: skipped and never recorded (`@owned`). Model overlays
   (`<name>.<key>.md`) get no index line (`note_overlay`).
4. `AssetInstaller#run`: guardrails, plugin, scripts (`#install_set` each: its `AssetState`s and the `ASSET_*` table),
   then `#retire_hooks` (an older record's `hooks/`); each set replaces the previous version's, an edited file copied to
   the trash first. requires_chi warnings for the plugin and
   rules. A file that is a symlink or resolves outside the bundle dir (`SourceFiles.linked?`) is skipped with a
   warning (a rule) or raises `InstallError` (the plugin, a script).
5. An upgrade's `prune_dropped_files`: each dropped file's `FileState` (`shipped: false`) and its `UPGRADE` / `FORCE` row: unchanged (`#edited?` false) → trash; edited → kept (`kept_pruned`); owned by another bundle → kept.
6. `verify_memory_checksums` (strict except a dev install, whose own tree may have stale shas; the warning only, since a
   run that refuses a mismatch (`refuse_mismatch: true`) never reaches it with one unless `--force`; `chi bundle check` flags them: a memory whose action takes the bundle's text, `Action#takes_source?`: installed, forced, an upgrade's or a re-install's fast-forward, or merged into a local edit; it checks the source file the write or merge takes its bytes from, so a dry run checks what it would bring in; a `Remerge` merge checks its incoming file too), `warn_missing_needs`.
7. `write_provenance` (manifest, not a dry run): each owned file's base comes from its action's `next_base`
   (`Installer#next_base`): the file on disk, which has the bundle's bytes; the incoming file for a merge, since the merged
   file holds the user's edit and taking it would make current == base, so the next upgrade would fast-forward over the
   edit (the edited signal stays `Provenance.unchanged?` false, the checksum else the base, which `chi bundle status` and uninstall's refusal read); and where the user's edit was
   kept (keep, conflict, whose `FileStanding::Behind` goes in `marks:`; a file the bundle dropped, kept_pruned, and a re-install's skipped edit take the same path by their
   action's `:recorded`): those keep the old base, so the next upgrade still sees the edit. One with no base stays without one (a nil in `Provenance#write`'s `files:`, which keeps the
   entry and its recorded checksum): taking the user's file would let the next upgrade fast-forward over it. A plain
   install carries the `conflict` mark of a file it skipped (`held_conflict_marks`: the `:hold_mark` cells), a newer source moving `version`
   included; it goes once the file has the incoming bytes. A plain install also keeps the record (the old base) of a file an earlier install
   owned and this version doesn't ship, while it is on disk (`dropped_owned_files`), so the next upgrade prunes it.
8. `detect_placeholders`.

A file system error in steps 3 to 5 (`Installer#replace_files`; a `.trash` it can't write, an edited file it can't read) is an
`InstallError` in `Trash.failure_message`'s words, as it is an `UninstallError` in `Uninstaller#run`. Each save comes before
its removal, so no edit is lost, and the record isn't written, so a retry is the same upgrade. Not atomic: files the
failed run already placed stay, and the intent journal says they are the bundle's.

**The intent journal.** After `check_named_files` and before the first write, a real run with a manifest writes
`.bundles/<name>/pending.json` (`Provenance#write_pending`, atomically like the record): `{"pending_format": 1,
"version": "2.0.0", "scope": "project", "target_dir": "/path/to/project-memories", "files": {"a.md": ["<sha256>"]}}`
(`pending_format` is its `StateFormat`, `PENDING_FORMAT`: a journal without it is an older chi's, the same members; a
newer chi's keeps its format and unknown keys through a retry's write, and the release corpus records one): the target
`version` is the latest run's target version, while `files` holds the union of incoming shas recorded by interrupted
runs for that scope/target directory. A retry of another version in the same target adds its incoming shas; a journal
for another scope directory is ignored. `Provenance#write` removes it with the record write; an uninstall's `rm_rf`
sweeps it. `FileState.of` reads it:
a file whose disk sha is one of its shas is that bundle's text at the pending version, owned and its own base (an entry
made up when the record has none), so a killed fresh install's copy isn't `:user_same` (kept as the user's for good) and
a killed upgrade's fast-forward isn't `:edited` (a conflict at the next version). Install, upgrade, uninstall and
`chi bundle status` all go through it. A file matching none of its shas follows the usual rules; a merged file isn't
journaled (its bytes are no bundle text). Not covered: a journal left by a run that failed before writing a file whose
text the user already had is read the same way.

Which files a plan asks `Merger::Upgrade` about is the caller's, and the lists differ, each less the files the bundle
doesn't own: the Installer's `MemoryFiles.select`; `ShippedUpdate.forecast`' every shipped `*.md`, so `chi update`'s plan
can name a file dropped from `files:` or now a symlink, which the upgrade doesn't merge: edited, it stays (`kept_pruned`, or `kept_shared` when another bundle has it too); `SystemBundle`'s dry
run the manifest's `files:`, so a manifest with none plans nothing (the shipped one lists its files).

Results are `@results` (file → `Installer::FileResult`: its `word`, a memory's `FileState` and action, a `note`),
summarised by `#summary` by word: a file that already holds the bundle's bytes (`:up_to_date`, a memory or a
rule/plugin/script, in a dry run as in the real run) is listed as `Up to date:`, and only the files really left
out (`:kept_own`, a memory's dry-run `:would_skip`) as `Skipped:`. A memory's dry-run word is its action's through
`Installer::DRY_WORDS`. A dry run's `would_update` (a plugin or script an upgrade would change) is `Would update:`; an asset
row is never `would_skip`.
`BundleCommand#version_line` heads the summary. It reads the old version from the installed record before the run and
the new one from the manifest: `NAME OLD → NEW` for a change, `NAME VER` otherwise, or `NAME VER (already current)` when
nothing changed and `Installer#current?` is true. In that case `Installer#summary(current: true)` leaves out `Up to date:`.
A plain install over a bundle already installed from the same source ends with `NAME was already
installed from SOURCE: its rules, plugin and scripts now match it and its record was rewritten`, plus
`; your own copies of its memories were kept (chi bundle upgrade NAME merges the bundle's changes into them)` when
a memory was left out as the user's (`:kept_own`: an edited one, or one the bundle doesn't own; a never-edited one takes the new text and isn't named there). An upgrade with conflicts keeps an
owned source dir alive (`#source_dir`) until `#cleanup_source!`, because the conflict agent reads the incoming
files; `BundleCommand#settle_conflicts` then runs `Provenance#resolve_conflicts`, which moves a base forward and keeps
the entry's description, only for a file the agent step changed that holds no markers (`Merger.markers?`), and whose incoming
copy is still there. Any other keeps its old base and mark, and the command exits `CONFLICTS_KEPT`.

## Builder#run, in order

`select_memories` (all but `index.md`/hidden; with `--files` the named ones + their overlays, else leaving out files
another installed bundle owns) → `checksum_memories` → `installed_parts` (`Builder::InstalledParts`: the same-name
installed bundle's rules, plugin, scripts, context providers, else the scope dir's `guardrails/`) →
`stage_files` + `write_manifest` (requires_chi, needs, settings… from the installed bundle's `InstalledBundles::Manifest`;
`trust_level` and `description` the CLI's, else that manifest's; a kept manifest's unknown keys carried, each with a
`unknown_key_line` warning) in a temp dir → `write_out` (zip, tar, tgz, or a new/empty dir). An installed
profile's name is refused (`refuse_profile!`): a build can't remake its includes.
