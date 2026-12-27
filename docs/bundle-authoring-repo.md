# A bundle in its own repo

A bundle can live in a git repo of its own. This page is for a bundle that chi **pins**: chi names one exact version of it, and takes only that. Any other bundle needs none of these rules: `chi bundle install https://…` takes a repo as it is.

A pin holds five things: the bundle's name, the repo's `https://` address, the tag, the tag's commit, and one digest (a sha256) over the bundle's files. When the tag points at another commit, or the digest differs, chi refuses the version and says what it expected and what it got. The user's own git address rewrites (`url.insteadOf`, for a mirror or a login) apply to the fetch; the commit and the digest still decide.

## The repo

- **The bundle is at the top**: `manifest.yml`, the memories, `plugin.rb`, `scripts/` and the rest, as [Writing a bundle](bundle-authoring.md) shows them.
- **Tests are in `spec/`**, in RSpec, on [chi's test kit](bundle-authoring-testing.md). A `test/` folder is refused, so no test is dropped without a word. `chi bundle new` writes a Minitest `test/`: rewrite it as a spec that starts with `require "samagotchi/testing/rspec"`. `chi bundle test` runs `spec/` when there is no `test/`.
- **Only regular files with plain ASCII paths.** A symlink, a submodule or another special file is refused anywhere in the repo, also in a file that is left out (a `CLAUDE.md` that links to `AGENTS.md`). So are two paths that differ only in case (`Notes/a.md` and `notes/b.md`): a Mac's disk would merge them.
- **A LICENSE at the top.** It ships with the bundle.

## What counts as the bundle

Everything in the tag, but:

- a path with a part that starts with a dot: `.github/`, `.gitignore`, `spec/.rspec`;
- these files at the top: README, CHANGELOG, CONTRIBUTING, CODE_OF_CONDUCT, SECURITY, AGENTS and CLAUDE (alone or with `.md`, `.markdown` or `.txt`), `Gemfile`, `Gemfile.lock`, `Rakefile` and `*.gemspec`.

A file the manifest lists under `files:` is always in, also a `security.md`. Everything else ships, so keep notes and helper scripts for the repo in a dot folder. A change of a left-out file doesn't change the digest; a change in `spec/` does.

Files are taken with the bytes of the commit: a `.gitattributes` (line ends, filters, Git LFS) changes nothing.

## A release

1. Set the manifest's `version:` and run `chi bundle check --fix`: every sha256 line must be right.
2. Commit, and tag that commit `v` + the version: `v0.2.1` for `version: 0.2.1`. No other form is read.
3. Never move a tag. Every change is a new version, also one that touches only `spec/`.

`requires_chi` names a chi that is **already released**. When a change needs a call that only chi's main has, wait for that release. `requires_chi_next` is for the bundles inside chi's repo; a pinned bundle that has it is refused.

## CI

Three lanes. **The released chi must pass**: it is what users have. **The oldest chi must pass too**, the one `requires_chi` names: without it that line is only a claim. **chi's main is a warning**: it shows early that a coming chi would break the bundle.

```yaml
on: [push, pull_request]
jobs:
  released-chi:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4" }
      - run: gem install samagotchi rspec --no-document
      - run: chi bundle check .
      - run: chi bundle test .
  oldest-chi:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4" }
      - run: |
          oldest=$(ruby -ryaml -e 'puts YAML.load_file("manifest.yml")["requires_chi"][/\d+(\.\d+)+/]')
          gem install rspec --no-document
          gem install samagotchi -v "$oldest" --no-document
      - shell: bash   # stops when check fails, not only grep
        run: |
          chi bundle check . | tee check.txt
          ! grep "^warn api" check.txt
      - run: chi bundle test .
        continue-on-error: true
  chi-main:
    runs-on: ubuntu-latest
    continue-on-error: true
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4" }
      - run: gem install samagotchi rspec --no-document   # for the gems chi needs
      - run: git clone --depth 1 https://github.com/dm1try/samagotchi "$RUNNER_TEMP/chi"
      - run: ruby -I "$RUNNER_TEMP/chi/lib" "$RUNNER_TEMP/chi/bin/chi" bundle test .
```

In the oldest chi's lane `check` loads the plugin there, and its `api` warning names a call that chi doesn't have (from chi 0.143.0 on; a call behind `ctx.respond_to?` is fine). That warning alone doesn't fail `check`, hence the `grep`. The tests may fail there without a fault in the bundle, when they use a helper the test kit got later (`bundle.after_turn`), so that step only informs. `chi bundle check` itself came in 0.86.0: with an older `requires_chi`, raise it or leave this lane out.

`check` warns that chi ships a bundle of this name (`clash`). That is expected for a bundle chi has, and a warning doesn't fail the run.

## What chi promises

- The names in [plugins.md, Stable for bundles](plugins.md#stable-for-bundles) don't go away at once: a renamed or removed one still works for one release, and that release's CHANGELOG names the new one. **Experimental** names may change without this.
- A new `chi.*` or `ctx.*` call can be used from the release that has it: raise `requires_chi` to that version.
