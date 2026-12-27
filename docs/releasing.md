# Releasing

samagotchi is published to rubygems.org as the gem `samagotchi` (command `chi`)
by GitHub Actions when a `v*` tag is pushed. Nothing publishes from a laptop:
there is no API key anywhere, and bundler's `rake release` is removed. An agent
can run the whole release; the user approves the notes before the tag and the
`release` environment after it.

## Versions

- **The gem and the system bundle share one version.** `lib/samagotchi/version.rb`
  and `lib/samagotchi/bundles/system/manifest.yml` are bumped together (a spec
  and `rake release:check` enforce it). The system bundle upgrades itself when
  chi starts.
- **Every other shipped bundle** (btw, check-in, guardrails, known-names,
  loop-guard, mcp, skills, slow-commands, agents-md, cost-cap, work-cap, source-links, github-pr, coordinator, claude-peer, codex-peer, vibe-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop, web-search, schedules, reflect, memory-history, and the profiles core and dev) has its own semver in its
  `manifest.yml` and, when it needs a newer chi, a `requires_chi:` line. They never upgrade by themselves: users run
  `chi update` (all of them, with the gem) or `chi bundle upgrade NAME`. So:
  - a change to a bundle's files bumps that bundle's `version:`
    (`rake bundles:check` fails otherwise, once there's a tag to compare with);
  - a bundle that uses something new in chi marks it in the same change with
    `requires_chi_next: true` (or a short reason) in its `manifest.yml`, and
    leaves `requires_chi` alone: raising it to a chi that isn't released yet
    would make chi on main refuse its own bundle outright — an unmet
    `requires_chi` now stops the install, not just the load (`--force` is the
    only way past it). `release:bump` raises a
    marked bundle's `requires_chi` to `">= X.Y.Z"` and drops the marker;
    `release:check` fails while a marker is left. chi itself ignores the key,
    and `bundles:check` notes it (and fails a marker that isn't `true` or a
    one-line string). `release:bump` touches no other `requires_chi` but a
    profile's (next point);
  - a bundle named in `bundles.lock.yml` is a copy from a git repo of its own, and its version comes from there: change
    and tag it in that repo ([bundle-authoring-repo.md](bundle-authoring-repo.md)), then run `rake bundles:pull`. Only
    a pull writes its folder; `bundles:check` fails on any other change;
  - a new `ctx.*` / `chi.*` call a plugin may make gets its release's version in `Plugin::Api::SINCE` once
    released (`chi bundle check`'s `requires-chi-floor` reads it); an unreleased one waits there as an `# Unreleased` comment, and
    `release:bump` moves each call it names up with the new version (`release:check` fails while a comment is left);
  - a new manifest key or shape gets its release's version in `BundleManifest::SINCE` the same way (check's
    `requires-chi-floor` reads it for the manifest too), waits as an `# Unreleased` comment while unreleased,
    and `release:bump` moves it up with the new version the same way;
  - a new shipped bundle joins a profile (`includes:` in `core` or `dev`; a
    spec checks that each bundle is in at most one profile and names the ones in none), and that profile's version
    goes up: `chi update` then installs only the new bundle for those who
    have the profile. A bundle in no profile is installed by name instead;
  - a profile's `requires_chi` is its members' highest: a member's raised
    floor raises its profile's too, with the profile's version. `release:bump`
    does both for a profile its `requires_chi_next` raises leave below a
    member (a patch bump of the profile's version, once per release); a floor raised by hand
    needs the profile raised by hand (`bundles:check` notes a profile below a
    member);
  - the release notes say "run `chi update`" and name the bundles whose
    version moved (what changed in each), not per-bundle upgrade steps.
- Pre-1.0: config and commands may change in a minor version (0.2 → 0.3); a
  patch version (0.2.0 → 0.2.1) is fixes only.

## CHANGELOG.md

[Keep a Changelog](https://keepachangelog.com/en/1.1.0/): user-facing lines
under `## [Unreleased]`, grouped as `### Added`, `### Changed`, `### Fixed`
(and `### Removed` / `### Security` when needed). Write them for someone who
uses chi, not for someone who reads the diff: what changed for them, in one
line each. A merge with a user-visible change adds its line; anything missed is
drafted at release time (`rake release:draft_changelog`). Internal refactors,
specs and docs-only changes don't get a line.

`rake release:bump[X.Y.Z]` turns `## [Unreleased]` into `## [X.Y.Z] - date`
under a fresh empty Unreleased, and updates the compare links at the bottom.
The release workflow uses that section, as printed by `rake release:notes[X.Y.Z]`,
as the GitHub release body.

## Tasks

| Task | What it does |
| --- | --- |
| `rake bundles:sha` | Recomputes the sha256 lines of every shipped bundle manifest (`files:`, `plugin:`, `scripts:`). It leaves the copies in `bundles.lock.yml` alone, and names one that differs from its pin. |
| `rake 'bundles:pull[NAME,vX.Y.Z]'` | Copies a version of a bundle that lives in its own repo into `lib/samagotchi/bundles/NAME` and writes its pin to `bundles.lock.yml`; review and commit both. The first pull of a bundle needs the repo's address too: `rake 'bundles:pull[NAME,vX.Y.Z,https://...]'`. It takes only a higher version (the locked one again repairs a damaged copy), a released `requires_chi` and a folder without uncommitted changes, and writes nothing when it refuses. |
| `rake bundles:check` | Every copy in `bundles.lock.yml` is what its pin says (no network; one that differs is reported alone, before the rest is checked). Sha lines match; every top-level `*.md` of a bundle is listed in its `files:` (an install takes only the listed ones); a bundle changed since the last `v*` tag has a higher version (skipped, with a note, before the first tag). Warns (doesn't fail) when such a bundle's `requires_chi` still admits the tagged chi: mark it `requires_chi_next` if the change uses anything new. Notes a bundle marked `requires_chi_next`, and a profile (`core`, `dev`) whose `requires_chi` is below a member's. The release workflow and `release:check` run it in full. |
| `rake 'bundles:check[ci]'` | The CI workflow's (every push and PR): the same, except the version check leaves out the system bundle, which is changed and unbumped between releases (`release:bump` moves its version with VERSION). A task argument, not `CI=1`: GitHub sets `CI` in the release workflow too. |
| `rake bundles:specs` | The shipped bundles' own specs (`lib/samagotchi/bundles/*/spec`) on the bundle test kit alone (no `spec_helper`), as an external bundle's run, in `SpecProcesses.picked` parallel processes balanced by the spec map. Its guard fails if `spec_helper` was loaded; `bundle-specs.yml` runs it, nightly and at a release. |
| `rake lint` / `rake lint:fix` | RuboCop over the repo (must report no offenses; CI runs it) / its safe autocorrect (`rubocop -a`). |
| `rake gem:validate`, `gem:build`, `gem:install`, `gem:clean` | Check the gemspec; build the gem into `pkg/`; build and install it locally; remove the built gems. |
| `rake release:draft_changelog` | A draft Unreleased section from the commit subjects since the last tag, grouped. Stdout only. |
| `rake release:bump[X.Y.Z]` | VERSION, the system manifest, Gemfile.lock, CHANGELOG, a compatibility corpus at `spec/compat/X.Y.Z/` written through the current state writers (with `wire/`: a real Engine and Bridge's replies and, in `wire/remote/`, chi web's answers to `chi --remote`, recorded twice and refused if the two differ), the corpora past the newest three deleted, refreshed `spec/shared/compat_wire/*.json` fixtures, `spec/web/public/exports_baseline.json` rebuilt from the public modules, and `requires_chi: ">= X.Y.Z"` for each bundle marked `requires_chi_next` (the marker dropped), then a profile left below a member's `requires_chi` raised to it, with a patch bump of its version (none when it moved since the last tag) and named in the CHANGELOG's "Update with `chi update`" line, and each entry an `# Unreleased` comment in `Plugin::Api::SINCE` or `BundleManifest::SINCE` names moved into the table at X.Y.Z (the comment dropped). No commit; commit the corpus, fixtures and baseline with the release. |
| `rake release:check` | Clean tracked tree, VERSION == system bundle, a CHANGELOG section, no `requires_chi_next` left, no `# Unreleased` comment left in `Plugin::Api::SINCE` or `BundleManifest::SINCE`, `bundles:check`, the Ruby specs with `parallel_rspec` (both roots: `spec` and the bundles' own `spec/`; one process per core, 24 at most, `PARALLEL_TEST_PROCESSORS=N` for another number), then at the same time `rake lint` (RuboCop), `npm run lint` (the web frontend's ESLint), `rake bundles:specs` and `npm test` (all four run to the end; the check then names each one that failed), `gem build`, then a clean install into a temp GEM_HOME, with docs on as in a user's `gem install` and stopped as failed after 300 s (`script/release/clean_install.rb`), that runs `chi --version`, `chi self` and `chi bundle list` with a temp HOME. Each step prints its time. Needs the network (gem dependencies). |
| `rake release:notes[X.Y.Z]` | Prints the CHANGELOG section (default: the current VERSION). |

## Runbook

The agent does each step and stops where the user has to say yes.

1. **Start from main, up to date and green.** `git checkout main && git pull`;
   CI on main is green. The nightly macOS run is optional: look at the last one
   (`gh run list --workflow macos.yml --branch main --limit 1`). A test that
   failed there is fixed first. A run GitHub gave no machine (the job has no
   steps) says nothing and holds nothing up: `rake release:check` on a Mac
   (step 5) covers macOS. Releasing from another system, start one
   (`gh workflow run macos.yml`) and wait for it. Look at the last nightly run
   of the bundles' own specs too
   (`gh run list --workflow bundle-specs.yml --branch main --limit 1`): CI on a
   push doesn't run them, so fix a red one before tagging. The release workflow
   checks ci.yml's run on the tag and runs the bundle specs itself, not the
   macOS suite.
2. **Draft the notes.** `bundle exec rake release:draft_changelog`, then edit
   `## [Unreleased]` in CHANGELOG.md into short user-facing lines. End with
   "Update with `chi update`", naming the bundles whose version moved since
   the last tag (`git diff vPREV -- lib/samagotchi/bundles/*/manifest.yml`).
   Pick the version: fixes only → patch, anything else → minor.
3. **The user approves the notes and the version.** Show them the section.
4. **Bump.** `bundle exec rake "release:bump[X.Y.Z]"`, review `git diff`: it
   names the bundles whose `requires_chi` it raised (their `requires_chi_next`
   markers are gone) and the profiles it raised with them (a patch bump of
   each one's version, none for a profile already bumped since the last tag),
   which it names in the CHANGELOG's "Update with `chi update`" line, and the
   SINCE entries it moved out of their `# Unreleased` comments. It also records
   the release's session, bridge, cards, schedules and bundle state, and a
   session's input file, note, continue intent and stop marker and a bundle's
   install journal, under
   `spec/compat/X.Y.Z/`. `SessionStores` supplies the cross-version
   session-sidecar files; the stale `starting` marker is its documented
   exception. The corpus also records in `wire/` what a worker answers its clients
   (`GET state`, `snapshot` idle and mid-turn, `tail`, and the session file,
   converted from its normalized inline recording to a fixed
   `messages-c0ffee01.jsonl` generation: `script/release/compat_wire.rb` runs a
   real Engine and Bridge with a scripted kernel, in process); commit those samples with the release so the
   next release's reader specs check them as N-1 data. The wire replies are
   recorded twice and must be equal: a bump that stops with "two recordings
   of wire/<file> differ at <JSON path>" found a field that changes per run
   (a new time, a random id, a measured number). Pin it in
   `CompatWire.normalise` (`*_ms`, `*_ms_sum` and `age` are pinned already, as is `last_turn.seconds`;
   an id the script chooses is better pinned at its source), check `spec/release/compat_wire_spec.rb`,
   and run the bump again (nothing is written when it stops). `wire/remote/`
   holds what chi web answers `chi --remote` (`script/release/compat_remote.rb`,
   `CompatRemote`: a real `Web::App` over a fixed state folder, no worker), one
   `{method, path, query, request, status, reply}` file per call; it is
   recorded twice too (a remote file's difference is pinned in
   `CompatRemote.pin`). A bump also stops when any wire file names the
   recording's machine ("names the recording's machine (/private/)": a /private
   realpath, a chi-compat- temp folder or the home folder the normaliser
   missed; the temp folder is `/compat-fixture` and the chi checkout
   `/compat-project` already), or when chi web would start a worker. The bump
   then deletes the corpora past the newest three (`CompatCorpora::KEPT`)
   and names them; commit the deletions with the release. The new
   VERSION may pass a compat shim's `remove_after` (`Compat::SHIMS`): once the
   shim is also at least 14 days old (`added_on`, `Compat::MIN_AGE_DAYS`),
   `spec/compat_spec.rb` names it, and the shim goes (or its date moves)
   before the release. The bump also refreshes `spec/shared/compat_wire/*.json`
   by running `UPDATE_COMPAT_WIRE=1 bundle exec rspec spec/compat/wire_readers_spec.rb`;
   rebuilds `spec/web/public/exports_baseline.json` from every public module
   except `vendor/`; commit both with the release. If either refresh fails, the
   bump is already written; follow its rerun command before reviewing or committing.
   The corpus also holds System 1's judgments log (`guardrails/judgments.jsonl`), its saved runs
   (`system_one/runs/`) and the context candidates' record (`context_candidates.jsonl`), written by
   `CompatMachineStores`; the bump stops when one names this machine.
5. **Check.** Add all release files, including the new compatibility corpus, then run it:
   `git add -A && git commit -m "Release X.Y.Z"` and `bundle exec rake release:check`.
   Fix anything it finds in new commits and run it again.
6. **Push main.** `git push origin main`; wait for CI to go green.
7. **Tag and push the tag.**
   `git tag -a vX.Y.Z -m "samagotchi X.Y.Z" && git push origin vX.Y.Z`
   (push the tag alone; never `--tags`, `--all` or `--mirror`).
8. **The user approves the `release` environment** in the Actions run
   (Review deployments → Approve).
9. **Watch the run.** `gh run watch` (or `gh run list --workflow release.yml`).
   It doesn't run core's suites again: it checks that the CI workflow succeeded
   on the tagged commit as a push to main (waiting while that run is still
   going, stopping if it failed or never ran) and runs the full
   `bundles:check`. Beside that it runs the bundles' own specs on the tagged
   commit (`bundle-specs.yml`); a red one stops the publish. If it was a flake,
   `gh run rerun RUN_ID --failed` runs the same commit again, with no new tag.
   Then it checks that the tag is `v` + VERSION and on main,
   builds the gem, pushes it with a trusted-publishing token and creates the
   GitHub release with the notes and the .gem attached.
10. **Verify the published gem** in a clean GEM_HOME, updated from the version
    before it (W.X.Y below):
    ```sh
    tmp=$(mktemp -d)
    export GEM_HOME=$tmp GEM_PATH=$tmp
    gem install rdoc --no-document                         # Ruby 4.0 keeps its own rdoc outside $tmp
    gem install samagotchi -v W.X.Y --no-document
    gem update samagotchi --document=ri                    # to X.Y.Z
    ls -d $tmp/doc/samagotchi-X.Y.Z/ri                     # the docs were built
    HOME=$tmp/home XDG_CONFIG_HOME=$tmp/home/.config XDG_STATE_HOME=$tmp/home/.local/state \
      $tmp/bin/chi --version                               # chi X.Y.Z
    ```
    and `chi self` the same way; then `unset GEM_HOME GEM_PATH`. The update builds
    the docs as a user's does, whatever your `~/.gemrc` says, and it builds them
    twice, where a `gem install` (the check in `release:check`) builds them once;
    one still at "Parsing documentation" after 5 minutes hangs for users too.
    Then tell the user; on their machine
    `gem update samagotchi` (and `chi desktop upgrade` if they use the desktop
    helper).

If the run fails before `gem push`, fix it on main, delete the tag
(`git push origin :refs/tags/vX.Y.Z && git tag -d vX.Y.Z`) and tag again. A
version that reached rubygems.org can never be pushed again: fix forward with
the next patch version.

## Bumping WorkerLink::PROTOCOL

`WorkerLink::PROTOCOL` (the `protocol` in a worker's `bridge.json`) is what an older chi web, terminal or schedule
tick refuses a newer worker on (`Skew`: 502 `worker_newer`, "Lost the session's worker", a skipped session), so a bump
makes every un-restarted older reader refuse every worker of the release. An additive link change (a new sidecar key,
Bridge route or `Bridge::FEATURES` name) is no bump: clients check a feature name, not a version. Bump only when an
older client would do damage driving a newer worker: a sidecar key, route or feature name removed, renamed or given a
new meaning, or the secret rule changed. Every bump needs the owner's OK and a CHANGELOG line ("older chi web and
terminals refuse workers of this release until restarted"). A worker on an older protocol is never refused (a restart
is suggested, never gated). `spec/worker_link_contract_spec.rb` holds each protocol's list (sidecar keys with their
JSON type, routes, features): it fails when an entry of the current protocol's list is missing. The fix is a bump with
a new list under the new number, the old list kept as history; removing the entry is not. The policy's one place in
code is the `PROTOCOL` comment in `lib/samagotchi/worker_link.rb`.

## One-time setup

Done once, before the first release, in one sitting (the pending publisher
expires):

1. **rubygems.org**: an account with MFA on. Profile → Trusted Publishers →
   *Create a pending trusted publisher* (the gem doesn't exist yet):
   gem name `samagotchi`, repository owner `dm1try`, repository name
   `samagotchi`, workflow filename `release.yml`, environment `release`;
   leave *workflow repository* blank. **A pending publisher expires 12 hours
   after it's created**: push the first tag within that window, or create it
   again. After the first push it becomes the gem's trusted publisher for good.
2. **GitHub, Settings → Environments → New environment `release`**: required
   reviewer = the maintainer; deployment branches and tags → selected, the tag
   pattern `v*`.
3. **GitHub, Settings → Rules → Rulesets → New tag ruleset**: target `v*`,
   restrict creations, updates and deletions to the maintainer (and the agent's
   credentials if they push tags), block force pushes.

## Yanking

A broken release is yanked, then fixed forward:

```sh
gem yank samagotchi -v X.Y.Z    # needs a rubygems.org login with MFA (an API key with the yank scope)
```

Yanking hides the version from installs; it can't be pushed again. Mark the
GitHub release as such (`gh release edit vX.Y.Z --prerelease` or edit its
notes: "yanked: …"), add a `### Fixed` line under Unreleased, and release the
next patch version.

## CI on Linux

The suite runs the same on Linux CI as on macOS, with no CI-only skips. A few
things differ there, and a new spec that trips on them fails only on CI:

- `CI` set marks every new session a test run, and `list_sessions` and
  friends leave test runs out. A spec that lists sessions makes them with
  `test_run: false`. `chi sessions list --live`/`--cwd`/`--format` and
  `chi note --all` show test runs when they run as one (`CI` set counts): a
  spec checking that they are hidden unsets `CI` or stubs
  `Session.test_session_env?`.
- The gems live under `vendor/bundle`: a child `ruby` started with a bare env
  (`unsetenv_others: true`) needs `GEM_HOME`/`GEM_PATH` to find nokogiri.
- Ruby 3.3's zlib raises `Zlib::BufError` when a thread interrupt lands in a
  deflate (ruby/zlib#57, fixed in Ruby 3.4's zlib): build gems in a child
  process, as `spec/gem_contents_spec.rb` does.

To run it locally, use Docker with the Ruby build CI uses
(`ruby-X.Y.Z-ubuntu-24.04-x64.tar.gz` from ruby/ruby-builder's releases) on
`ubuntu:24.04` with `LANG=C.UTF-8`, `zip` and `git`, and run
`CI=1 BUNDLE_PATH=… bundle exec rspec spec lib/samagotchi/bundles/*/spec`.
