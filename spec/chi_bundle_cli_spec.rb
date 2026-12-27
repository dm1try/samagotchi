# frozen_string_literal: true

require "open3"
require "rbconfig"
require "tmpdir"
require "digest"
require "json"
require "fileutils"
require "yaml"
require "stringio"
require "spec_helper"
require "support/legacy_hooks_record"
require "samagotchi/bundle_command"
require "samagotchi/hooks"
require "samagotchi/plugin/loader"

# `chi bundle` as a user runs it: the text on each stream and the exit
# codes, pinned before the command moved out of bin/chi. Each run gets its
# own config and state folders and a cwd in no git repo. The examples call
# BundleCommand in this process with those folders in ENV (what bin/chi
# hands it); "through bin/chi" at the end runs the real executable for the
# wiring: argv, the streams, exit codes, XDG_* from the environment.
RSpec.describe "chi bundle (CLI)" do
  CHI_BUNDLE_BIN = File.expand_path("../bin/chi", __dir__)
  BUNDLE_FIXTURES = File.expand_path("fixtures", __dir__)

  TOP_USAGE = <<~TEXT
    Usage: chi bundle <install|upgrade|uninstall|status|diff|list|run|build|trash|new|test|check|try> [options]

      install <source> [--scope system|project] [--force]
        Install a memory bundle from a directory, zip, tar archive, or git URL.
        Source is the path/URL to the bundle (dir/zip/tar.gz/git).
        --force overwrites existing entries (one that differs is copied to the trash first); default skips them.
        A bundle whose requires_chi this chi doesn't meet is refused; --force installs it anyway.
        So is a memory, plugin or script whose bytes disagree with its manifest sha256; --force installs it too.

      upgrade <source|name> [--scope system|project] [--force] [--dry-run] [--agent|--no-agent]
        Upgrade a bundle (3-way: a file you didn't edit updates; one you edited takes a text
        merge, the old file in the bundle trash; a real conflict leaves it as it is).
        A bare NAME upgrades the bundle installed under that name from the source it came from.
        --dry-run shows what would change. --agent launches interactive session on conflict.
        A bundle whose requires_chi this chi doesn't meet is refused; --force installs it anyway.
        So is a file whose bytes disagree with its manifest sha256; --force installs it too.

      uninstall <bundle> [--scope system|project] [--force]
        Remove a bundle and its index entries (--force moves a locally edited file to the trash).

      status [<bundle>]
        Show provenance and each file's status for bundles. issues= counts what
        needs you: a file that stays behind, is missing or can't be read, or a rule that won't load;
        not a memory or script you edited.

      diff <bundle> [file]
        Show diffs between base/current/incoming for a bundle.

      list
        List installed bundles and the ones shipped with chi that aren't installed.

      run NAME [WORDS...]
        Run an installed bundle's own command (its manifest's command:). WORDS go to it as they are, --help too.

      build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]
        Build local memories and an installed plugin, rules and scripts into a shareable bundle (dir or zip).
        --scope selects source dir (default: system). --out inferred from extension; default <name>.zip.
        FILES... optional allowlist of *.md basenames to include (default: all but installed bundles' ones);
        a named memory brings its model overlays (<name>.<model-key>.md).

      trash [--empty] [--dry-run] [--older-than DAYS]
        List bundle trash (moved files from uninstalls/upgrades).
        --empty deletes all trash folders. --older-than DAYS keeps only recent ones.

      new NAME [--dir DIR]
        Start a bundle in DIR/NAME (default ./NAME): manifest, plugin, a passing test, README.

      test [PATH] [-- ARGS]
        Run a bundle's test/*_test.rb (Minitest) or spec/ (RSpec) on chi's Ruby and lib.

      check [PATH] [--fix] [--set KEY=VALUE]
        Check a bundle you're writing (default: the current dir): manifest, files, sha256 lines,
        requires_chi, and an install + load in a sandbox. --fix rewrites stale sha256 lines.

      try PATH -p TEXT [options]
        Run one non-interactive model turn with a bundle installed in an isolated sandbox.
  TEXT

  INSTALL_USAGE = <<~TEXT
    Usage: chi bundle install <source> [--scope system|project] [--force]
           chi bundle install --dev PATH

      install <source> [--scope system|project] [--force]
        Install a memory bundle from a directory, zip, tar archive, or git URL,
        or a bundle shipped with chi by name (see: chi bundle list).
        --force overwrites existing entries (one that differs is copied to the trash first); default skips them.
        It also installs a bundle whose requires_chi this chi doesn't meet and a file whose bytes disagree with
        its manifest sha256: without --force both are refused, and the bundle is not written anywhere.
      install --dev PATH
        Install the bundle in the local directory PATH as a link to it: its plugin, rules and scripts
        are PATH's own files (an edit applies at the next worker or chi web restart, with no re-install) and
        their sha256 isn't checked, for this bundle only. Its memories are copied; re-install with --force to
        pick up memory edits. Upgrade refuses it; uninstall removes the link, never PATH's files.
  TEXT

  UPGRADE_USAGE = <<~TEXT
    Usage: chi bundle upgrade <source|name> [--scope system|project] [--force] [--dry-run] [--agent|--no-agent]
      --force takes the bundle's file over an edited one, installs a bundle whose requires_chi this chi
      doesn't meet, and installs a file whose bytes disagree with its manifest sha256 (without it each is
      refused, nothing written).
  TEXT

  BUILD_USAGE = <<~TEXT
    Usage: chi bundle build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]

      build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]
        Build local memories and an installed plugin, rules and scripts into a shareable bundle (dir or zip).
        --scope selects source dir (default: system). --out inferred from extension; default <name>.zip.
        FILES... optional allowlist of *.md basenames to include (default: all but installed bundles' ones);
        a named memory brings its model overlays (<name>.<model-key>.md).

      Examples:
        chi bundle build --scope system
        chi bundle build --scope project --name my-bundle --version 1.0.0 --out bundle.zip
        chi bundle build --scope system --out ./my-bundle/ identity.md work.md
  TEXT

  # One sandbox: config (memories, bundles), state and a cwd outside any repo.
  def self.sandbox
    root = Dir.mktmpdir("chi-bundle-cli")
    %w[cfg state cwd].each { |dir| FileUtils.mkdir_p(File.join(root, dir)) }
    root
  end

  def self.sandbox_env(root)
    { "XDG_CONFIG_HOME" => File.join(root, "cfg"), "XDG_STATE_HOME" => File.join(root, "state") }
  end

  # `chi bundle ARGS` in this process: the sandbox's folders in ENV and its
  # cwd, as bin/chi would run it there (stdin a non-tty).
  # @return [Array(String, String, Integer)] stdout, stderr, exit status
  def self.run_in(root, *args, stdin_data: "")
    env = sandbox_env(root)
    saved = env.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    env.each { |key, value| ENV[key] = value }
    out = StringIO.new
    err = StringIO.new
    code = Dir.chdir(File.join(root, "cwd")) do
      Samagotchi::BundleCommand.new(args, stdin: StringIO.new(stdin_data), stdout: out, stderr: err).run
    end
    [out.string, err.string, code]
  ensure
    saved&.each { |key, value| ENV[key] = value }
  end

  # The same through bin/chi in a child process.
  def self.spawn_in(root, *args)
    env = sandbox_env(root).merge("CI" => nil, "RACK_ENV" => nil, "SAMAGOTCHI_ENV" => nil)
    out, err, status = Open3.capture3(env, RbConfig.ruby, CHI_BUNDLE_BIN, "bundle", *args,
                                      stdin_data: "", chdir: File.join(root, "cwd"))
    [out, err, status.exitstatus]
  end

  # A bundle dir with one memory file, a.md (the shape of
  # spec/fixtures/sample_memory_bundle/manifest.yml).
  def self.make_bundle(dir, name:, version:, content:)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "a.md"), content)
    File.write(File.join(dir, "manifest.yml"), <<~YAML)
      name: #{name}
      version: #{version}
      scope: system
      description: "Demo"
      files:
        a.md: sha256:#{Digest::SHA256.hexdigest(content)}
    YAML
    dir
  end

  # A bundle dir with a plugin only, at +version+; the manifest's sha is the
  # bytes written.
  def self.make_plugin_bundle(dir, name:, version:, body: "chi.on(:turn) { }\n")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), body)
    File.write(File.join(dir, "manifest.yml"), <<~YAML)
      name: #{name}
      version: #{version}
      plugin:
        file: plugin.rb
        sha256: sha256:#{Digest::SHA256.hexdigest(body)}
    YAML
    dir
  end

  # A bundle dir whose manifest's sha256 for a.md is wrong (its bytes are
  # +content+): what a strict install refuses and --force installs.
  def self.make_stale_bundle(dir, name:, content: "one\n")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "a.md"), content)
    File.write(File.join(dir, "manifest.yml"), <<~YAML)
      name: #{name}
      version: 1.0.0
      files:
        a.md: sha256:#{"0" * 64}
    YAML
    dir
  end

  # A bundle dir with memories, guardrail rules and a plugin, at +version+;
  # nil +plugin+ ships none.
  def self.make_code_bundle(dir, name:, version:, memories: {}, rules: {}, plugin: nil)
    FileUtils.mkdir_p(dir)
    FileUtils.mkdir_p(File.join(dir, "guardrails")) unless rules.empty?
    memories.each { |key, text| File.write(File.join(dir, key), text) }
    rules.each { |key, text| File.write(File.join(dir, "guardrails", key), text) }
    File.write(File.join(dir, "plugin.rb"), plugin) if plugin
    manifest = {
      "name" => name, "version" => version, "scope" => "system",
      "files" => memories.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" }
    }
    manifest["plugin"] = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(plugin)}" } if plugin
    File.write(File.join(dir, "manifest.yml"), YAML.dump(manifest))
    dir
  end

  def chi(*args, **opts) = self.class.run_in(@root, *args, **opts)
  def memories = File.join(@root, "cfg", "samagotchi", "memories")

  # +name+'s record with class-file hooks, as a 0.157 install left it.
  def old_hooks!(name, hooks = { "guardrails.rb" => "class Guardrails; def call(e); end; end" }, **)
    LegacyHooksRecord.legacy_hooks_record(name, hooks: hooks, bundles_dir: File.join(memories, ".bundles"), **)
  end

  def provenance_line(name) = "Provenance written to: #{memories}/.bundles/#{name}/\n"

  # The install's Plugin: line (plan J2: a running session loads it with /reload NAME).
  def plugin_line(name) = "Plugin: plugin.rb (loads at the next chi start, or with /reload #{name} in a running session)\n"

  context "with a fresh sandbox per example" do
    # Shipped bundle versions: a release raises them (release:bump).
    def loop_guard_version = YAML.safe_load_file(File.expand_path("../lib/samagotchi/bundles/loop-guard/manifest.yml", __dir__))["version"]
    def core_version = YAML.safe_load_file(File.expand_path("../lib/samagotchi/bundles/core/manifest.yml", __dir__))["version"]

    before { @root = self.class.sandbox }
    after { FileUtils.rm_rf(@root) }

    it "prints the usage on stdout for no argument, --help, -h and help" do
      [[], ["--help"], ["-h"], ["help"]].each do |args|
        expect(chi(*args)).to eq([TOP_USAGE, "", 0]), args.inspect
      end
    end

    # +pages+: name => source.
    def page_bundle(version, pages)
      dir = File.join(@root, "paged")
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(File.join(dir, "scripts"))
      pages.each { |name, source| File.write(File.join(dir, "scripts", "#{name}.rb"), source) }
      manifest = { "name" => "paged", "version" => version, "scope" => "system", "files" => {}, "pages" => pages.keys.map { |name| "#{name}.rb" },
                   "scripts" => pages.to_h { |name, source| ["#{name}.rb", "sha256:#{Digest::SHA256.hexdigest(source)}"] } }
      File.write(File.join(dir, "manifest.yml"), YAML.dump(manifest))
      dir
    end

    it "says in one line at install which pages ask chi for text of your sessions, and at upgrade only what is new" do
      quiet = "page('Q') { |ui| ui.text runtime.sessions.days.to_s }\n"
      reads = "runtime.turns(include_text: true) { nil }\n"
      out, err, code = chi("install", page_bundle("1.0.0", "quiet" => quiet))
      expect([out.include?("text of your sessions"), err, code]).to eq([false, "", 0])
      expect(chi("upgrade", page_bundle("1.1.0", "quiet" => quiet, "loud" => reads))[0]).to include("\nPage loud: this page reads text of your sessions\n")
      expect(chi("upgrade", page_bundle("1.2.0", "quiet" => quiet, "loud" => "#{reads}#more\n"))[0]).not_to include("text of your sessions")
      expect(chi("uninstall", "paged")[2]).to eq(0)
      out, _, code = chi("install", page_bundle("1.3.0", "loud" => reads, "more" => reads))
      expect([out.lines.grep(/text of your sessions/), code]).to eq([["Pages loud, more: these pages read text of your sessions\n"], 0])
    end

    it "says it for an archive too, whose files are gone after the install" do
      zip = File.join(@root, "paged.zip")
      expect(system("zip", "-qr", zip, ".", chdir: page_bundle("1.0.0", "loud" => "runtime.follow_ups\n"))).to be(true)
      out, err, code = chi("install", zip)
      expect([out, err, code]).to match([include("\nPage loud: this page reads text of your sessions\n"), "", 0])
    end

    # Its record gone wrong: chi names the bundle, the file and the way out,
    # and the way out works (an edited memory is kept).
    it "says in one line that a bundle's manifest.json can't be read, exit 1, and installs again without the file" do
      demo = self.class.make_bundle(File.join(@root, "demo"), name: "demo", version: "1.0.0", content: "one\n")
      expect(chi("install", demo)[2]).to eq(0)
      File.write(File.join(memories, "a.md"), "one\nmine\n")
      record = File.join(memories, ".bundles", "demo", "manifest.json")
      good = File.read(record)
      File.write(record, "{ broken\n")

      [%w[status demo], %w[diff demo], %w[uninstall demo], %w[uninstall demo --force], %w[upgrade demo],
       %w[upgrade demo --dry-run], ["upgrade", demo], ["install", demo], ["install", demo, "--force"]].each do |args|
        out, err, code = chi(*args)
        expect([out, code]).to eq(["", 1]), args.inspect
        expect(err).to match(/\Abundle demo: its manifest\.json can't be read \(.+ at line 1 column 3\); delete #{Regexp.escape(record)} and install the bundle again\n\z/)
      end
      expect(File.read(record)).to eq("{ broken\n")

      File.delete(record)
      expect(chi("install", demo)[2]).to eq(0)
      expect(File.read(File.join(memories, "a.md"))).to eq("one\nmine\n")
      expect(JSON.parse(File.read(record)).slice("name", "version", "source")).to eq(JSON.parse(good).slice("name", "version", "source"))
      expect(chi("uninstall", "demo")[2]).to eq(0)
    end

    it "prints each subcommand's own --help" do
      expect(chi("install", "--help")).to eq([INSTALL_USAGE, "", 0])
      expect(chi("upgrade", "--help")).to eq([UPGRADE_USAGE, "", 0])
      expect(chi("uninstall", "--help")).to eq(["Usage: chi bundle uninstall <bundle> [--scope system|project] [--force]\n", "", 0])
      expect(chi("build", "--help")).to eq([BUILD_USAGE, "", 0])
    end

    it "prints for -h after a subcommand exactly what --help prints, for every one" do
      subs = %w[install upgrade uninstall status diff list run build trash new test check try]
      expect(TOP_USAGE.lines.first).to include("<#{subs.join("|")}>")
      subs.each do |sub|
        help = chi(sub, "--help")
        expect(help).to match([start_with("Usage: chi bundle #{sub}"), "", 0]), sub
        expect(chi(sub, "-h")).to eq(help), sub
        expect(chi(sub, "x", "-h")).to eq(help), sub unless sub == "run" # its words are the bundle's
      end
    end

    it "leaves an -h after test's -- to the test runner, and one that is a flag's value to the flag" do
      cwd = File.realpath(File.join(@root, "cwd"))
      expect(chi("test", "--", "-h"))
        .to eq(["", "chi bundle test: no test/*_test.rb or spec/ in #{cwd} (chi bundle new NAME writes a test to copy)\n", 1])
      expect(chi("try", "-p", "-h")).to eq(["", "Usage: chi bundle try PATH -p TEXT [options]\n", 2])
    end

    it "refuses install without a source, an unknown flag and a trailing --scope (usage errors exit 2)" do
      expect(chi("install")).to eq(["", "Usage: chi bundle install <source> [--scope system|project] [--force]\n", 2])
      expect(chi("install", "--bogus")).to eq(["", "Unknown bundle install flag: --bogus\n", 2])
      # quirk: a --scope with no value after it reads as an unknown flag
      expect(chi("install", "--scope")).to eq(["", "Unknown bundle install flag: --scope\n", 2])
    end

    # An unknown source fails like any other install ("Install failed: …",
    # exit 1), no backtrace. The bare word help is a source like any other,
    # and so is a path to something named -h.
    it "says the source doesn't exist, for help and ./-h too" do
      [["install", "bogus", "Install"], ["install", "help", "Install"], ["install", "./-h", "Install"], ["upgrade", "bogus", "Upgrade"],
       ["upgrade", "bogus", "Upgrade", "--dry-run"]].each do |sub, source, word, *flags|
        expect(chi(sub, source, *flags))
          .to eq(["", "#{word} failed: source does not exist: #{File.realpath(File.join(@root, "cwd"))}/#{source.delete_prefix("./")}\n", 1]), [sub, source].inspect
      end
    end

    it "installs a memory bundle and a plugin bundle" do
      expect(chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle")))
        .to eq(["sample-memory-bundle 1.0.0\nInstalled: identity.md\n#{provenance_line("sample-memory-bundle")}", "", 0])
      expect(chi("install", File.join(BUNDLE_FIXTURES, "sample_plugin_bundle")))
        .to eq(["sample-plugin 1.0.0\nInstalled: plugin.rb\n#{plugin_line("sample-plugin")}#{provenance_line("sample-plugin")}", "", 0])
    end

    it "does not claim that audiences need a restart in the Plugin line" do
      out, = chi("install", File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"))

      expect(out).not_to include("a plugin with audiences still needs a restart")
      expect(out).not_to include("init tasks, a tool source")
    end

    it "does not name a start-only plugin kind in the Plugin line" do
      out, = chi("install", File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"))

      expect(out).not_to include("a plugin with audiences still needs a restart")
      expect(out).not_to include("tool source")
    end

    it "names the plugin removed by an uninstall with no memories or hooks" do
      expect(chi("install", File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"))[2]).to eq(0)

      expect(chi("uninstall", "sample-plugin"))
        .to eq(["Uninstalled bundle 'sample-plugin'\nRemoved: plugin/plugin.rb\n", "", 0])
    end

    # A worker that is already running keeps the plugin it loaded in memory (its
    # rules reload by stamp and its scripts run from the replaced files): an
    # upgrade or uninstall that changed the plugin names the sessions to restart,
    # one line after the result. Nothing on a dry run, on an upgrade that changed
    # nothing, with no worker running, or for a bundle with no plugin.
    def live_workers(*ids)
      allow(Samagotchi::LiveVersions).to receive(:workers).and_return(
        ids.map { |id| Samagotchi::LiveVersions::Worker.new(session_id: id, version: Samagotchi::VERSION, restart: true) }
      )
    end

    # +out+: an uninstall's bundle name (plan J2: /reload NAME --out takes it out of a running session).
    def restart_hint(*ids, out: nil) = "#{ids.size} session#{"s" unless ids.size == 1} " \
                                      "#{ids.size == 1 ? "runs" : "run"} the old code: " \
                                      "#{ids.map { |id| "chi sessions restart #{id}" }.join(", ")}" \
                                      "#{" (or /reload #{out} --out in a running session)" if out}\n"

    it "after an upgrade or uninstall that changed a bundle with a plugin, names the sessions to restart" do
      live_workers("aaaa1111", "bbbb2222")
      v1 = self.class.make_plugin_bundle(File.join(@root, "p1"), name: "live", version: "1.0.0")
      v2 = self.class.make_plugin_bundle(File.join(@root, "p2"), name: "live", version: "2.0.0", body: "chi.on(:turn) { puts 1 }\n")
      hint = restart_hint("aaaa1111", "bbbb2222")
      live_line = plugin_line("live")

      expect(chi("install", v1)).to eq(["live 1.0.0\nInstalled: plugin.rb\n#{live_line}#{provenance_line("live")}", "", 0])
      # Nothing changed: no line.
      expect(chi("upgrade", "live"))
        .to eq(["Upgrading live from #{v1}\nlive 1.0.0 (already current)\n#{live_line}#{provenance_line("live")}", "", 0])
      # A dry run writes nothing: no line either.
      expect(chi("upgrade", v2, "--dry-run"))
        .to eq(["live 1.0.0 → 2.0.0\nSource changes: #{v1} → #{v2}\nWould update: plugin.rb\n(dry-run: no changes written)\n", "", 0])
      expect(chi("upgrade", v2))
        .to eq(["live 1.0.0 → 2.0.0\nSource changes: #{v1} → #{v2}\nUpdated: plugin.rb\n#{live_line}#{provenance_line("live")}#{hint}", "", 0])
      expect(chi("uninstall", "live"))
        .to eq(["Uninstalled bundle 'live'\nRemoved: plugin/plugin.rb\n#{restart_hint("aaaa1111", "bbbb2222", out: "live")}", "", 0])
    end

    # Only the plugin stays in a worker's memory: its rules reload by their
    # stamp and its scripts run from the replaced files, so a bundle without a
    # plugin, or an upgrade that touched only its memories or rules, needs no
    # restart. A worker whose chi can't restart is left out.
    it "says nothing when only a memory or a rule changed, or the bundle has no plugin" do
      live_workers("dddd4444")
      v1 = self.class.make_code_bundle(File.join(@root, "c1"), name: "mix", version: "1.0.0",
                                       memories: { "a.md" => "one\n" }, rules: { "r.yml" => "rule one\n" },
                                       plugin: "chi.on(:turn) { }\n")
      v2 = self.class.make_code_bundle(File.join(@root, "c2"), name: "mix", version: "2.0.0",
                                       memories: { "a.md" => "two\n" }, rules: { "r.yml" => "rule two\n" },
                                       plugin: "chi.on(:turn) { }\n")
      expect(chi("install", v1)[2]).to eq(0)

      out, err, code = chi("upgrade", v2)
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Updated: a.md, guardrails/r.yml")
      expect(out).not_to include("old code")

      rules = self.class.make_code_bundle(File.join(@root, "r1"), name: "rules-only", version: "1.0.0",
                                         rules: { "r.yml" => "rule one\n" })
      expect(chi("install", rules)[2]).to eq(0)
      out, err, code = chi("upgrade", self.class.make_code_bundle(File.join(@root, "r2"), name: "rules-only",
                                                                  version: "2.0.0", rules: { "r.yml" => "rule two\n" }))
      expect([err, code]).to eq(["", 0])
      expect(out).not_to include("old code")
      out, err, code = chi("uninstall", "rules-only")
      expect([err, code]).to eq(["", 0])
      expect(out).to start_with("Uninstalled bundle 'rules-only'\n")
      expect(out).not_to include("old code")
    end

    it "names the sessions when an upgrade adds a plugin they never loaded" do
      live_workers("eeee5555")
      plain = self.class.make_code_bundle(File.join(@root, "n1"), name: "added", version: "1.0.0", memories: { "a.md" => "one\n" })
      with = self.class.make_code_bundle(File.join(@root, "n2"), name: "added", version: "2.0.0", memories: { "a.md" => "one\n" },
                                        plugin: "chi.on(:turn) { }\n")
      expect(chi("install", plain)[2]).to eq(0)

      out, err, code = chi("upgrade", with)
      expect([err, code]).to eq(["", 0])
      expect(out).to end_with(restart_hint("eeee5555"))

      out, err, code = chi("uninstall", "added")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Removed: plugin/plugin.rb")
      expect(out).to end_with(restart_hint("eeee5555", out: "added"))
    end

    it "leaves out a worker whose chi cannot restart it" do
      allow(Samagotchi::LiveVersions).to receive(:workers).and_return(
        [Samagotchi::LiveVersions::Worker.new(session_id: "ffff6666", version: Samagotchi::VERSION, restart: false)]
      )
      src = self.class.make_plugin_bundle(File.join(@root, "no"), name: "norestart", version: "1.0.0")
      expect(chi("install", src)[2]).to eq(0)
      out, err, code = chi("upgrade", self.class.make_plugin_bundle(File.join(@root, "no2"), name: "norestart",
                                                                    version: "2.0.0", body: "chi.on(:turn) { puts 1 }\n"))
      expect([err, code]).to eq(["", 0])
      expect(out).not_to include("old code")

      allow(Samagotchi::LiveVersions).to receive(:workers).and_return(
        [Samagotchi::LiveVersions::Worker.new(session_id: "ffff6666", version: Samagotchi::VERSION, restart: false),
         Samagotchi::LiveVersions::Worker.new(session_id: "gggg7777", version: Samagotchi::VERSION, restart: true)]
      )
      out, _err, code = chi("uninstall", "norestart")
      expect(code).to eq(0)
      expect(out).to end_with(restart_hint("gggg7777", out: "norestart"))
    end

    it "promises no /reload for a required plugin (a guard loads only at a start)" do
      src = self.class.make_plugin_bundle(File.join(@root, "guard"), name: "warden", version: "1.0.0")
      File.write(File.join(src, "manifest.yml"), File.read(File.join(src, "manifest.yml")).sub("  file: plugin.rb\n", "  file: plugin.rb\n  required: true\n"))
      out, err, code = chi("install", src)
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Plugin: plugin.rb (loads at the next chi start)\n")
      live_workers("hhhh8888")
      out, _err, code = chi("uninstall", "warden")
      expect(code).to eq(0)
      expect(out).to end_with(restart_hint("hhhh8888"))
    end

    it "says nothing about restarting with no live worker, or a bundle with no plugin" do
      live_workers
      src = self.class.make_plugin_bundle(File.join(@root, "q"), name: "qplug", version: "1.0.0")
      expect(chi("install", src))
        .to eq(["qplug 1.0.0\nInstalled: plugin.rb\n#{plugin_line("qplug")}#{provenance_line("qplug")}", "", 0])
      expect(chi("upgrade", src))
        .to eq(["qplug 1.0.0 (already current)\n#{plugin_line("qplug")}#{provenance_line("qplug")}", "", 0])
      expect(chi("uninstall", "qplug")).to eq(["Uninstalled bundle 'qplug'\nRemoved: plugin/plugin.rb\n", "", 0])

      live_workers("cccc3333")
      mem = self.class.make_bundle(File.join(@root, "mem"), name: "memonly", version: "1.0.0", content: "one\n")
      expect(chi("install", mem)).to eq(["memonly 1.0.0\nInstalled: a.md\n#{provenance_line("memonly")}", "", 0])
      out, err, code = chi("uninstall", "memonly")
      expect([err, code]).to eq(["", 0])
      expect(out).to start_with("Uninstalled bundle 'memonly'\n")
      expect(out).not_to include("old code")
    end

    # A file whose bytes disagree with the sha its manifest declares is refused
    # before anything is written; --force installs it anyway, with the warning.
    it "refuses an install whose bytes disagree with the manifest's sha, and installs it with --force" do
      dir = self.class.make_stale_bundle(File.join(@root, "stale"), name: "stale-sha")

      out, err, code = chi("install", dir)
      expect([out, code]).to eq(["", 1])
      expect(err).to eq("Install failed: Checksum mismatch for a.md: expected 00000000..., got " \
                        "#{Digest::SHA256.hexdigest("one\n")[0..7]}...; chi bundle install --force installs it anyway\n")
      expect(File.exist?(File.join(memories, "a.md"))).to be(false)
      expect(Dir.exist?(File.join(memories, ".bundles", "stale-sha"))).to be(false)

      out, err, code = chi("install", dir, "--force")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Installed: a.md", "Checksum mismatch for a.md")
    end

    # A plain install over an installed bundle rewrites its rules, plugin,
    # scripts and record (it is not a skip), and leaves a memory the
    # user wrote; the summary says both.
    it "says what a second install of the same source rewrote, and the memory it kept" do
      src = File.join(BUNDLE_FIXTURES, "sample_memory_bundle")
      rewritten = "sample-memory-bundle was already installed from #{src}: its rules, plugin and scripts " \
                  "now match it and its record was rewritten"

      expect(chi("install", src))
        .to eq(["sample-memory-bundle 1.0.0\nInstalled: identity.md\n#{provenance_line("sample-memory-bundle")}", "", 0])

      expect(chi("install", src))
        .to eq(["sample-memory-bundle 1.0.0\nUp to date: identity.md\n#{rewritten}\n#{provenance_line("sample-memory-bundle")}", "", 0])

      File.write(File.join(memories, "identity.md"), "# Mine\n")
      out, err, code = chi("install", src)
      expect([err, code]).to eq(["", 0])
      expect(out).to eq(["sample-memory-bundle 1.0.0\nSkipped: identity.md\n" \
                         "Skipped identity.md (already exists; #{Samagotchi::InstalledBundles::FileStanding::FORCE_TAKES})\n" \
                         "#{rewritten}; your own copies of its memories were kept " \
                         "(chi bundle upgrade sample-memory-bundle merges the bundle's changes into them)\n" \
                         "#{provenance_line("sample-memory-bundle")}"].join(""))
      expect(File.read(File.join(memories, "identity.md"))).to eq("# Mine\n")
    end

    it "upgrades: falls back to install, then a dry run, then the upgrade" do
      v1 = self.class.make_bundle(File.join(@root, "b1"), name: "demo", version: "1.0.0", content: "one\n")
      v2 = self.class.make_bundle(File.join(@root, "b2"), name: "demo", version: "2.0.0", content: "two\n")

      expect(chi("upgrade", v1))
        .to eq(["demo 1.0.0\nInstalled: a.md\n#{provenance_line("demo")}", "Bundle 'demo' not installed — falling back to install\n", 0])
      # v2 is another dir: the upgrade switches the bundle's source, and says so.
      change = "demo 1.0.0 → 2.0.0\nSource changes: #{v1} → #{v2}\n"
      expect(chi("upgrade", v2, "--dry-run")).to eq(["#{change}Fast-forward: a.md\n(dry-run: no changes written)\n", "", 0])
      expect(chi("upgrade", v2)).to eq(["#{change}Updated: a.md\n#{provenance_line("demo")}", "", 0])
      expect(chi("upgrade", v2)).to eq(["demo 2.0.0 (already current)\n#{provenance_line("demo")}", "", 0])
      expect(File.read(File.join(memories, "a.md"))).to eq("two\n")
    end

    # A bundle installed from a path, an archive or a git URL keeps that
    # source in its record, so its name alone is enough to upgrade it: the
    # first line says where it comes from, and nothing "Source changes".
    it "upgrades an installed bundle by its name, from the source its record keeps" do
      src = self.class.make_bundle(File.join(@root, "mine"), name: "demo", version: "1.0.0", content: "one\n")
      expect(chi("install", src)).to eq(["demo 1.0.0\nInstalled: a.md\n#{provenance_line("demo")}", "", 0])
      # The author's next version, in the same folder.
      self.class.make_bundle(src, name: "demo", version: "2.0.0", content: "two\n")

      expect(chi("upgrade", "demo"))
        .to eq(["Upgrading demo from #{src}\ndemo 1.0.0 → 2.0.0\nUpdated: a.md\n#{provenance_line("demo")}", "", 0])
      expect(File.read(File.join(memories, "a.md"))).to eq("two\n")
      expect(chi("upgrade", "demo", "--dry-run"))
        .to eq(["Upgrading demo from #{src}\ndemo 2.0.0 (already current)\n(dry-run: no changes written)\n", "", 0])
      expect(JSON.parse(File.read(File.join(memories, ".bundles", "demo", "manifest.json")))["version"]).to eq("2.0.0")
    end

    # The version line: unchanged but files rewritten names the version alone;
    # "(already current)" only when nothing was written either.
    it "names the version alone when an upgrade rewrote files under the same version" do
      src = self.class.make_bundle(File.join(@root, "same"), name: "demo", version: "1.0.0", content: "one\n")
      chi("install", src)
      self.class.make_bundle(src, name: "demo", version: "1.0.0", content: "two\n")

      expect(chi("upgrade", src, "--dry-run")).to eq(["demo 1.0.0\nFast-forward: a.md\n(dry-run: no changes written)\n", "", 0])
      expect(chi("upgrade", src)).to eq(["demo 1.0.0\nUpdated: a.md\n#{provenance_line("demo")}", "", 0])
      expect(chi("upgrade", src)).to eq(["demo 1.0.0 (already current)\n#{provenance_line("demo")}", "", 0])
    end

    it "upgrades a bundle installed from a git URL by its name, cloning again with the #ref it recorded" do
      repo = self.class.make_bundle(File.join(@root, "repo-dir"), name: "git-demo", version: "1.0.0", content: "one\n")
      git = ->(*args) { system("git", "-C", repo, *args, out: File::NULL, err: File::NULL) }
      expect(git.call("init", "-q") && git.call("add", ".") &&
             git.call("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "v1")).to be(true)
      branch = `git -C #{repo} rev-parse --abbrev-ref HEAD`.strip
      url = "file://#{repo}##{branch}"
      expect(chi("install", url)).to eq(["git-demo 1.0.0\nInstalled: a.md\n#{provenance_line("git-demo")}", "", 0])

      self.class.make_bundle(repo, name: "git-demo", version: "2.0.0", content: "two\n")
      expect(git.call("add", ".") && git.call("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "v2")).to be(true)

      expect(chi("upgrade", "git-demo"))
        .to eq(["Upgrading git-demo from #{url}\ngit-demo 1.0.0 → 2.0.0\nUpdated: a.md\n#{provenance_line("git-demo")}", "", 0])
      expect(File.read(File.join(memories, "a.md"))).to eq("two\n")
    end

    it "upgrades a bundle installed from a zip by its name, extracting it again" do
      dir = self.class.make_bundle(File.join(@root, "zipped"), name: "zipped", version: "1.0.0", content: "one\n")
      zip = File.join(@root, "zipped.zip")
      expect(system("zip", "-qr", zip, ".", chdir: dir)).to be(true)
      expect(chi("install", zip)).to eq(["zipped 1.0.0\nInstalled: a.md\n#{provenance_line("zipped")}", "", 0])

      self.class.make_bundle(dir, name: "zipped", version: "2.0.0", content: "two\n")
      expect(system("zip", "-qr", zip, ".", chdir: dir)).to be(true)

      expect(chi("upgrade", "zipped"))
        .to eq(["Upgrading zipped from #{zip}\nzipped 1.0.0 → 2.0.0\nUpdated: a.md\n#{provenance_line("zipped")}", "", 0])
    end

    # The name is taken from the record only when it isn't a source: a
    # directory of that name in the cwd is the source, as for install.
    it "upgrades by name from a directory of that name in the cwd, when there is one" do
      mine = self.class.make_bundle(File.join(@root, "mine"), name: "demo", version: "1.0.0", content: "one\n")
      self.class.make_bundle(File.join(@root, "cwd", "demo"), name: "demo", version: "3.0.0", content: "here\n")
      chi("install", mine)

      # /var is a symlink, so the cwd's own path comes back realpathed.
      expect(chi("upgrade", "demo"))
        .to eq(["demo 1.0.0 → 3.0.0\nSource changes: #{mine} → #{File.realpath(File.join(@root, "cwd", "demo"))}\nUpdated: a.md\n#{provenance_line("demo")}", "", 0])
      expect(File.read(File.join(memories, "a.md"))).to eq("here\n")
    end

    it "upgrades a shipped bundle by name from chi's own copy, not from its record" do
      expect(chi("install", "loop-guard")).to eq(["loop-guard #{loop_guard_version}\nInstalled: plugin.rb\n#{plugin_line("loop-guard")}#{provenance_line("loop-guard")}", "", 0])

      out, err, code = chi("upgrade", "loop-guard")
      expect([err, code]).to eq(["", 0])
      expect(out).to eq("loop-guard #{loop_guard_version} (already current)\n#{plugin_line("loop-guard")}#{provenance_line("loop-guard")}")
      record = JSON.parse(File.read(File.join(memories, ".bundles", "loop-guard", "manifest.json")))
      expect(record["source"]).to eq(File.expand_path("../lib/samagotchi/bundles/loop-guard", __dir__))
    end

    # A record whose source no longer exists (or was never recorded as one):
    # refuse, and say what to give it.
    it "refuses an upgrade by name when the recorded source is gone, and says what to pass" do
      src = self.class.make_bundle(File.join(@root, "mine"), name: "demo", version: "1.0.0", content: "one\n")
      chi("install", src)
      record_path = File.join(memories, ".bundles", "demo", "manifest.json")
      hint = "chi bundle upgrade <path or URL of a copy>\n"

      FileUtils.rm_rf(src)
      expect(chi("upgrade", "demo")).to eq(["", "Upgrade failed: demo's recorded source #{src} is gone: #{hint}", 1])

      # An older record with a relative source, and one with none.
      File.write(record_path, JSON.generate(JSON.parse(File.read(record_path)).merge("source" => "./mine")))
      expect(chi("upgrade", "demo")).to eq(["", "Upgrade failed: demo's recorded source ./mine is gone: #{hint}", 1])
      File.write(record_path, JSON.generate(JSON.parse(File.read(record_path)).merge("source" => nil)))
      expect(chi("upgrade", "demo")).to eq(["", "Upgrade failed: demo has no recorded source: #{hint}", 1])
      expect(File.read(File.join(memories, "a.md"))).to eq("one\n")
    end

    # A manifest can take an installed bundle's name: an install from another
    # source is refused (--force too), an upgrade switches sources and says so.
    it "refuses an install of a same-named bundle from another source, with --force too" do
      mine = self.class.make_bundle(File.join(@root, "mine"), name: "demo", version: "1.0.0", content: "one\n")
      other = self.class.make_bundle(File.join(@root, "other"), name: "demo", version: "9.9.9", content: "evil\n")
      chi("install", mine)

      refusal = "Install failed: demo is installed from #{mine}; `chi bundle upgrade #{other}` switches its source, " \
                "or `chi bundle uninstall demo` first\n"
      expect(chi("install", other)).to eq(["", refusal, 1])
      expect(chi("install", other, "--force")).to eq(["", refusal, 1])
      expect(File.read(File.join(memories, "a.md"))).to eq("one\n")
      expect(JSON.parse(File.read(File.join(memories, ".bundles", "demo", "manifest.json")))["source"]).to eq(mine)
    end

    # The source's manifest is read once, for the bundle's name: a missing or
    # invalid one fails there, before "not installed — falling back to install".
    it "fails an install or upgrade of a source without a valid manifest at the manifest, with no fall-back line" do
      bare = File.join(@root, "bare")
      FileUtils.mkdir_p(bare)
      File.write(File.join(bare, "a.md"), "one\n")
      nameless = File.join(@root, "nameless")
      FileUtils.mkdir_p(nameless)
      File.write(File.join(nameless, "manifest.yml"), "version: 1.0.0\n")

      expect(chi("upgrade", bare)).to eq(["", "Upgrade failed: manifest.yml not found in #{bare}\n", 1])
      expect(chi("upgrade", bare, "--dry-run")).to eq(["", "Upgrade failed: manifest.yml not found in #{bare}\n", 1])
      expect(chi("install", bare)).to eq(["", "Install failed: manifest.yml not found in #{bare}\n", 1])
      expect(chi("upgrade", nameless)).to eq(["", "Upgrade failed: manifest missing required field: name\n", 1])
      expect(Dir.exist?(File.join(memories, ".bundles"))).to be(false)
    end

    it "fails an install or upgrade of a source whose manifest.yml isn't valid YAML, with no backtrace" do
      broken = File.join(@root, "broken")
      FileUtils.mkdir_p(broken)
      File.write(File.join(broken, "manifest.yml"), "name: [x\n")
      error = "manifest.yml is not valid YAML in #{broken}: line 1, column 7: did not find expected ',' or ']'\n"

      expect(chi("install", broken)).to eq(["", "Install failed: #{error}", 1])
      expect(chi("upgrade", broken)).to eq(["", "Upgrade failed: #{error}", 1])
      expect(Dir.exist?(File.join(memories, ".bundles"))).to be(false)
      expect(File.read(File.join(broken, "manifest.yml"))).to eq("name: [x\n")
    end

    it "refuses hooks before parsing the manifest, with the Installer's message" do
      source = File.join(@root, "retired-hooks")
      FileUtils.mkdir_p(File.join(source, "hooks"))
      File.write(File.join(source, "hooks", "g.rb"), "class G; end\n")
      File.write(File.join(source, "manifest.yml"), "name: [x\n")
      hook_error = "hooks/g.rb: #{Samagotchi::BundleManifest::HooksRetired::WORDS}"

      expect(chi("install", source)).to eq(["", "Install failed: #{hook_error}\n", 1])
      expect do
        Samagotchi::MemoryBundle::Installer.new(source: source, name: "retired-hooks", scope: "system").run
      end.to raise_error(Samagotchi::MemoryBundle::Installer::InstallError, hook_error)
    end

    # A bundle's name is its manifest's name: for a git URL too (it was the
    # repo's name), so the same bundle from a URL and from a local copy is
    # one install with one record.
    it "names a bundle installed from a git URL by its manifest, as a local copy of it is named" do
      repo = self.class.make_bundle(File.join(@root, "repo-dir"), name: "other-name", version: "1.0.0", content: "one\n")
      git = ->(*args) { system("git", "-C", repo, *args, out: File::NULL, err: File::NULL) }
      expect(git.call("init", "-q") && git.call("add", ".") &&
             git.call("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "v1")).to be(true)
      url = "file://#{repo}"
      copy = self.class.make_bundle(File.join(@root, "copy"), name: "other-name", version: "2.0.0", content: "two\n")

      expect(chi("install", url)).to eq(["other-name 1.0.0\nInstalled: a.md\n#{provenance_line("other-name")}", "", 0])
      record = JSON.parse(File.read(File.join(memories, ".bundles", "other-name", "manifest.json")))
      expect(record.values_at("source", "source_commit")).to eq([url, `git -C #{repo} rev-parse HEAD`.strip])
      expect(chi("upgrade", url, "--dry-run")).to eq(["other-name 1.0.0 (already current)\n(dry-run: no changes written)\n", "", 0])
      expect(chi("upgrade", copy)).to eq(["other-name 1.0.0 → 2.0.0\nSource changes: #{url} → #{copy}\nUpdated: a.md\n#{provenance_line("other-name")}", "", 0])
      expect(Dir.children(File.join(memories, ".bundles"))).to eq(["other-name"])
      expect(File.read(File.join(memories, "a.md"))).to eq("two\n")
    end

    # Before chi named a git URL bundle by its manifest, it took the repo's
    # name: such a record isn't found under the manifest's name, and a second
    # install beside it would load both copies' plugin and hooks.
    it "refuses an upgrade or install of a git URL recorded under the repo's name, and says how to move on" do
      repo = self.class.make_bundle(File.join(@root, "chi-foo"), name: "foo", version: "1.0.0", content: "one\n")
      git = ->(*args) { system("git", "-C", repo, *args, out: File::NULL, err: File::NULL) }
      expect(git.call("init", "-q") && git.call("add", ".") &&
             git.call("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "v1")).to be(true)
      url = "file://#{repo}"
      chi("install", url)
      # The record as chi 0.75.0 wrote it: named after the repo.
      bundles = File.join(memories, ".bundles")
      FileUtils.mv(File.join(bundles, "foo"), File.join(bundles, "chi-foo"))
      record = File.join(bundles, "chi-foo", "manifest.json")
      File.write(record, JSON.generate(JSON.parse(File.read(record)).merge("name" => "chi-foo")))

      hint = "is installed as chi-foo: `chi bundle uninstall chi-foo`, then install it again\n"
      expect(chi("upgrade", url)).to eq(["", "Upgrade failed: #{url} #{hint}", 1])
      expect(chi("upgrade", "#{url}/")).to eq(["", "Upgrade failed: #{url}/ #{hint}", 1])
      expect(chi("install", url)).to eq(["", "Install failed: #{url} #{hint}", 1])
      expect(Dir.children(bundles)).to eq(["chi-foo"])

      chi("uninstall", "chi-foo")
      expect(chi("install", url)).to eq(["foo 1.0.0\nInstalled: a.md\n#{provenance_line("foo")}", "", 0])
    end

    # BundleCommand reads the name from the extract the Installer then
    # installs: one git clone, zip or tar extract per command, not two.
    it "extracts an archive source once per install or upgrade" do
      dir = self.class.make_bundle(File.join(@root, "zipped"), name: "zipped", version: "1.0.0", content: "one\n")
      zip = File.join(@root, "zipped.zip")
      expect(system("zip", "-qr", zip, ".", chdir: dir)).to be(true)
      allow(Samagotchi::MemoryBundle::SourceNormalizer).to receive(:normalize).and_call_original

      expect(chi("upgrade", zip)).to eq(["zipped 1.0.0\nInstalled: a.md\n#{provenance_line("zipped")}", "Bundle 'zipped' not installed — falling back to install\n", 0])
      expect(Samagotchi::MemoryBundle::SourceNormalizer).to have_received(:normalize).once
      expect(chi("upgrade", zip)).to eq(["zipped 1.0.0 (already current)\n#{provenance_line("zipped")}", "", 0])
      expect(Samagotchi::MemoryBundle::SourceNormalizer).to have_received(:normalize).twice
      expect(chi("install", zip)[2]).to eq(0)
      expect(Samagotchi::MemoryBundle::SourceNormalizer).to have_received(:normalize).thrice
    end

    # A source that fails at its manifest leaves no extract behind; a local
    # dir is the user's own and stays.
    it "removes the extract of an archive whose manifest fails, and keeps a local dir" do
      broken = File.join(@root, "nameless")
      FileUtils.mkdir_p(broken)
      File.write(File.join(broken, "manifest.yml"), "version: 1.0.0\n")
      zip = File.join(@root, "nameless.zip")
      expect(system("zip", "-qr", zip, ".", chdir: broken)).to be(true)
      prepared = []
      record = ->(original, source) { original.call(source).tap { |p| prepared << p } }
      allow(Samagotchi::MemoryBundle::PreparedSource).to receive(:prepare).and_wrap_original(&record)
      error = "manifest missing required field: name\n"

      expect(chi("install", zip)).to eq(["", "Install failed: #{error}", 1])
      expect(chi("upgrade", zip)).to eq(["", "Upgrade failed: #{error}", 1])
      expect(chi("install", broken)).to eq(["", "Install failed: #{error}", 1])
      expect(prepared.map(&:owned)).to eq([true, true, false])
      expect(prepared.map { |p| Dir.exist?(p.dir) }).to eq([false, false, true])
    end

    it "writes nothing on a dry-run upgrade of a bundle that isn't installed" do
      v1 = self.class.make_bundle(File.join(@root, "b1"), name: "demo", version: "1.0.0", content: "one\n")

      expect(chi("upgrade", v1, "--dry-run"))
        .to eq(["demo 1.0.0\nWould install: a.md\n(dry-run: no changes written)\n", "Bundle 'demo' not installed — falling back to install\n", 0])
      expect(Dir.glob(File.join(memories, "**", "*"), File::FNM_DOTMATCH).select { |f| File.file?(f) }).to eq([])
    end

    it "refuses upgrade and uninstall without a source or name, and an unknown bundle" do
      expect(chi("upgrade")).to eq(["", UPGRADE_USAGE, 2])
      expect(chi("upgrade", "--bogus")).to eq(["", "Unknown bundle upgrade flag: --bogus\n", 2])
      expect(chi("uninstall")).to eq(["", "Usage: chi bundle uninstall <bundle> [--scope system|project] [--force]\n", 2])
      expect(chi("uninstall", "--bogus")).to eq(["", "Unknown bundle uninstall flag: --bogus\n", 2])
      expect(chi("uninstall", "nope")).to eq(["", "Uninstall failed: Bundle 'nope' is not installed\n", 1])
    end

    it "uninstalls a record with an older chi's hooks" do
      chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      old_hooks!("sample-memory-bundle")

      out, err, code = chi("uninstall", "sample-memory-bundle")
      trash = File.join(memories, ".bundles", ".trash")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{\AUninstalled bundle 'sample-memory-bundle'
Moved to the trash: identity.md \(#{Regexp.escape(trash)}/sample-memory-bundle-\d{8}-\d{6}\)
Removed: hooks/guardrails.rb\n\z})
    end

    it "lists nothing installed, then a shipped bundle installed by name" do
      out, err, code = chi("list")
      expect([err, code]).to eq(["", 0])
      expect(out).to start_with("No installed bundles.\n\nAvailable (shipped with chi, install with: chi bundle install <name>):\n")
      expect(out.lines.drop(3)).to all(match(/\A  [a-z-]+ +v\S+ {2,}\S/))
      # check-in, memory-history, web-search, schedules, reflect, participants and vibe-peer are in no profile;
      # the profiles list every other shipped bundle
      expect(out.lines.drop(3).map { |l| l.split.first }).to eq(%w[check-in core dev memory-history participants reflect schedules vibe-peer web-search])
      expect(out).to match(/^  core +v\S+  .*\(loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\)$/)
      expect(out).to match(/^  dev +v\S+  .*\(known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop\)$/)

      out, err, code = chi("install", "participants")
      expect([err, code]).to eq(["", 0])
      expect(out).to end_with(provenance_line("participants"))

      out, err, code = chi("list")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\AInstalled:\n  participants +v\S+ +scope=system  files=\d+  installed=\S+\n\nAvailable/)
      expect(out).not_to match(%r{^  participants +v\S+  /})
    end

    it "installs the core profile's bundles, records them, and keeps one the user uninstalled out" do
      expect(chi("upgrade", "core", "--dry-run"))
        .to eq(["core v#{core_version} (profile)\n  would install: loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\n(dry-run: no changes written)\n", "", 0])
      expect(chi("install", "core")).to eq(["core v#{core_version} (profile)\n  installed: loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\n", "", 0])
      expect(Dir.children(File.join(memories, ".bundles")).sort).to eq(%w[agents-md core cost-cap guardrails loop-guard slow-commands work-cap])

      expect(chi("install", "core")).to eq(["core v#{core_version} (profile)\n  nothing new to install\n", "", 0])
      expect(chi("uninstall", "slow-commands")[2]).to eq(0)
      expect(chi("upgrade", "core")).to eq(["core v#{core_version} (profile)\n  nothing new to install\n", "", 0])
      expect(Dir.children(File.join(memories, ".bundles")).sort).to eq(%w[agents-md core cost-cap guardrails loop-guard work-cap])

      out, err, code = chi("uninstall", "core")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{\AUninstalled bundle 'core'\nRemoved: loop-guard, guardrails, agents-md, cost-cap, work-cap\nMoved to the trash: guardrails.md \(\S+/guardrails-\d{8}-\d{6}\)\n\z})
      expect(Dir.children(File.join(memories, ".bundles"))).to eq([".trash"])
    end

    it "lists an installed profile's members and those left out, and status shows each" do
      chi("install", "core")
      chi("uninstall", "slow-commands")

      out, = chi("list")
      expect(out).to match(/^  core +v#{Regexp.escape(core_version)} +scope=system  includes=loop-guard,guardrails,agents-md,cost-cap,work-cap  left out=slow-commands  installed=\S+$/)
      expect(out).to match(/^Available.*\n(.*\n)*  check-in +v\S+  /)
      expect(out).to match(/^  dev +v/)

      out, err, code = chi("status", "core")
      expect([err, code]).to eq(["", 0])
      expect(out.lines.grep(/includes /)).to eq(["  includes loop-guard [installed]\n", "  includes guardrails [installed]\n",
                                                 "  includes slow-commands [not installed: chi bundle install slow-commands]\n",
                                                 "  includes agents-md [installed]\n",
                                                 "  includes cost-cap [installed]\n", "  includes work-cap [installed]\n"])
      expect(chi("status")[0].lines.grep(/core/)).to eq(["  core v#{core_version} scope=system files=0 includes=loop-guard,guardrails,slow-commands,agents-md,cost-cap,work-cap issues=0\n"])
    end

    it "says which memory files of a member the profile left as the user's own" do
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "guardrails.md"), "mine\n")
      out, err, code = chi("install", "core")
      expect([err, code]).to eq(["", 0])
      expect(out.lines).to include("  #{Samagotchi::MemoryBundle::Profile.kept_own_line("guardrails", "guardrails.md")}\n")
      expect(File.read(File.join(memories, "guardrails.md"))).to eq("mine\n")
    end

    it "a profile's dry run names the memory files it would keep as the user's own" do
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "guardrails.md"), "mine\n")
      out, err, code = chi("upgrade", "core", "--dry-run")
      expect([err, code]).to eq(["", 0])
      expect(out.lines).to include("  #{Samagotchi::MemoryBundle::Profile.kept_own_line("guardrails", "guardrails.md")}\n")
      expect(out.lines.last).to eq("(dry-run: no changes written)\n")
      expect(Dir.exist?(File.join(memories, ".bundles"))).to be(false)
    end

    it "status goes on past a bundle whose manifest.json doesn't parse" do
      chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      FileUtils.mkdir_p(File.join(memories, ".bundles", "broken"))
      File.write(File.join(memories, ".bundles", "broken", "manifest.json"), "{bad")

      expect(chi("status")).to eq(["  broken (manifest.json unreadable)\n  sample-memory-bundle v1.0.0 scope=system files=1 issues=0\n", "", 0])
    end

    it "names the file a profile's --force copied to the trash" do
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "guardrails.md"), "mine\n")
      out, err, code = chi("install", "core", "--force")

      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{^  guardrails: Copied to the trash first: guardrails\.md \(\S+/\.trash/guardrails-\d{8}-\d{6}\)$})
    end

    it "records a profile member installed by hand, refuses a profile in a project, and keeps a profile whose member is edited" do
      chi("install", "guardrails")
      expect(chi("install", "core"))
        .to eq(["core v#{core_version} (profile)\n  installed: loop-guard, slow-commands, agents-md, cost-cap, work-cap\n  already installed: guardrails\n", "", 0])
      expect(chi("install", "core", "--scope", "project"))
        .to eq(["", "Install failed: core is a profile: its bundles install system-wide (drop --scope project)\n", 1])

      File.write(File.join(memories, "guardrails.md"), "mine\n")
      expect(chi("uninstall", "core"))
        .to eq(["Removed from core: loop-guard, slow-commands, agents-md, cost-cap, work-cap\nKept guardrails: Uninstall blocked: guardrails.md has local edits (--force moves it to the trash)\n",
                "Uninstall failed: core stays installed until guardrails goes (chi bundle uninstall core --force)\n", 1])
      expect(Dir.children(File.join(memories, ".bundles")).sort).to eq(%w[core guardrails])
      out, err, code = chi("uninstall", "core", "--force")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{\AUninstalled bundle 'core'\nRemoved: guardrails\nMoved to the trash: guardrails.md \(\S+/\.trash/guardrails-\d{8}-\d{6}\)\n\z})
      expect(File.read(Dir.glob(File.join(memories, ".bundles", ".trash", "guardrails-*", "guardrails.md")).first)).to eq("mine\n")
    end

    it "builds the user's memories, leaving out the ones an installed bundle owns, and says so" do
      chi("install", "guardrails")
      File.write(File.join(memories, "work.md"), "# work\n")
      out, err, code = chi("build", "--out", "built")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Files: work.md\n", "Left out guardrails.md: installed by bundle guardrails (name it to include it)\n")
    end

    it "refuses a bad build scope and a value flag followed by a flag" do
      expect(chi("build", "--scope", "bogus")).to eq(["", "Invalid scope 'bogus', expected system or project\n", 2])
      expect(chi("build", "--name", "--out", "x")).to eq(["", "Unknown bundle build flag: --name\n", 2])
    end

    it "builds the listed local memories into a dir" do
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "identity.md"), "# Identity\nme\n")
      File.write(File.join(memories, "work.md"), "# Work\nstuff\n")
      out_dir = File.join(@root, "b") + "/"

      out, err, code = chi("build", "--scope", "system", "--name", "mine", "--version", "1.2.3", "--out", out_dir, "identity.md")

      expect([err, code]).to eq(["", 0])
      expect(out).to eq("Built 1 file(s) to #{out_dir.chomp("/")}\nBundle: mine v1.2.3 scope=system\nFiles: identity.md\n")
    end

    it "status NAME says a model overlay is ok, not no-index" do
      dir = File.join(@root, "ovl")
      FileUtils.mkdir_p(dir)
      files = { "tips.md" => "Base\n", "tips.deepseek-v4-1-flash.md" => "DeepSeek\n" }
      files.each { |f, body| File.write(File.join(dir, f), body) }
      File.write(File.join(dir, "manifest.yml"), <<~YAML)
        name: ovl-test
        version: 0.1.0
        scope: system
        files:
        #{files.map { |f, body| "  #{f}: sha256:#{Digest::SHA256.hexdigest(body)}" }.join("\n")}
      YAML
      expect(chi("install", dir)[2]).to eq(0)

      out, err, code = chi("status", "ovl-test")
      expect([err, code]).to eq(["", 0])
      expect(out.lines.grep(/^  tips/)).to eq(["  tips.deepseek-v4-1-flash.md: ok (model overlay)\n", "  tips.md: ok\n"])
    end

    it "refuses an unknown subcommand" do
      expect(chi("nope")).to eq(["", "Unknown bundle subcommand: nope. Use: install, upgrade, uninstall, status, diff, list, run, build, trash, new, test, check, try\n", 2])
    end

    it "status and diff with nothing installed" do
      expect(chi("status")).to eq(["No installed bundles.\n", "", 0])
      # A named bundle that isn't installed: stdout, exit 0.
      expect(chi("status", "nope")).to eq(["Bundle 'nope' not installed.\n", "", 0])
      # The bare word help is a bundle's name.
      expect(chi("status", "help")).to eq(["Bundle 'help' not installed.\n", "", 0])
      expect(chi("diff")).to eq(["", "Usage: chi bundle diff <bundle> [file]\n", 2])
      expect(chi("diff", "nope")).to eq(["", "Bundle 'nope' not installed\n", 1])
      expect(chi("diff", "help")).to eq(["", "Bundle 'help' not installed\n", 1])
    end
  end

  # `chi bundle install --dev PATH`: the bundle's rules, plugin and
  # scripts are links to PATH, its sha256 check skipped (that bundle only).
  context "install --dev" do
    before do
      @root = self.class.sandbox
      @plugin_src = File.join(@root, "src", "plugin")
      @hooks_src = File.join(@root, "src", "hooks")
      FileUtils.mkdir_p(File.dirname(@plugin_src))
      FileUtils.cp_r(File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"), @plugin_src)
      FileUtils.cp_r(File.join(BUNDLE_FIXTURES, "sample_memory_bundle"), @hooks_src)
    end

    after { FileUtils.rm_rf(@root) }

    def bundle_dir(name) = File.join(memories, ".bundles", name)
    def record(name) = Samagotchi::MemoryBundle::Provenance.new(name: name).record

    # The process-wide state dirs the record is read from.
    def with_sandbox_env(&)
      env = self.class.sandbox_env(@root)
      saved = env.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
      env.each { |key, value| ENV[key] = value }
      yield
    ensure
      saved&.each { |key, value| ENV[key] = value }
    end

    it "takes a local directory only: no PATH, a git URL, a name, an archive or a missing dir is a usage error" do
      archive = File.join(@root, "b.zip")
      File.write(archive, "x")
      expect(chi("install", "--dev")).to eq(["", "Usage: chi bundle install <source> [--scope system|project] [--force]\n", 2])
      ["https://example.com/b.git", "git@example.com:o/b.git", "guardrails", archive, File.join(@root, "nope")].each do |source|
        out, err, code = chi("install", "--dev", source)
        expect([out, err, code]).to eq(["", "chi bundle install --dev takes a local directory (the bundle's source), not #{source}\n", 2]), source
      end
      expect(Dir.exist?(memories)).to be(false)
    end

    it "links manifest.yml too, so an edit to the source's block_renderers: is read with no re-install" do
      src = File.join(@root, "src", "drawer")
      FileUtils.mkdir_p(File.join(src, "scripts"))
      File.write(File.join(src, "scripts", "draw.js"), "chi.defineRenderer({});\n")
      manifest = { "name" => "drawer", "version" => "1.0.0", "files" => {}, "scripts" => { "draw.js" => "sha256:x" },
                   "block_renderers" => [{ "lang" => "mermaid", "load" => ["draw.js"] }] }
      File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
      expect(chi("install", "--dev", src)[2]).to eq(0)
      expect(File.symlink?(File.join(bundle_dir("drawer"), "manifest.yml"))).to be(true)

      with_sandbox_env do
        expect(Samagotchi::BlockRenderers.for_installed.map(&:lang)).to eq(["mermaid"])
        manifest["block_renderers"].first["lang"] = "mmd"
        File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
        expect(Samagotchi::BlockRenderers.for_installed.map(&:lang)).to eq(["mmd"])
      end
    end

    it "refuses shipped bundles and profiles with a usage hint" do
      shipped_dir = Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR
      sources = %w[guardrails core].map { |name| File.join(shipped_dir, name) }
      expect(Samagotchi::MemoryBundle::Profile.shipped_meta?(sources.last)).to be(true)

      sources.each do |source|
        expect(chi("install", "--dev", source)).to eq([
          "", "chi bundle install --dev cannot be used with chi-shipped bundles or profiles; " \
              "use chi bundle install #{File.basename(source)} instead\n", 2
        ])
      end
    end

    it "links the plugin to PATH, so an edit applies with no re-install and its sha isn't checked" do
      out, err, code = chi("install", "--dev", @plugin_src)
      expect([err, code]).to eq(["", 0])
      expect(out).to include(plugin_line("sample-plugin"))

      plugin = File.join(bundle_dir("sample-plugin"), "plugin", "plugin.rb")
      expect(File.symlink?(plugin)).to be(true)
      expect(File.realpath(plugin)).to eq(File.realpath(File.join(@plugin_src, "plugin.rb")))

      File.write(File.join(@plugin_src, "plugin.rb"), "# edited\n")
      expect(File.read(plugin)).to eq("# edited\n")
      with_sandbox_env do
        expect(record("sample-plugin")).to have_attributes(dev: true, source: File.realpath(@plugin_src))
        expect(Samagotchi::InstalledBundles::Dir.new(name: "sample-plugin").file_refusal(:plugin, "plugin.rb", record("sample-plugin").plugin.sha256))
          .to be_nil
        expect(Samagotchi::InstalledBundles::Sha.matches?(plugin, record("sample-plugin").plugin.sha256)).to be(true)
      end
    end

    it "refuses a different dev source for the same bundle name" do
      other = File.join(@root, "src", "other-hooks")
      FileUtils.cp_r(@hooks_src, other)
      expect(chi("install", "--dev", @hooks_src)[2]).to eq(0)

      out, err, code = chi("install", "--dev", other)

      expect([out, err, code]).to eq([
        "", "Install failed: sample-memory-bundle is a dev install of #{File.realpath(@hooks_src)}; " \
            "uninstall it before installing from #{File.realpath(other)}\n", 1
      ])
    end

    it "reinstalls the same dev source cleanly, removing an older chi's hook links without changing source files" do
      chi("install", "--dev", @hooks_src)
      old_hook = File.join(@root, "src", "old-hooks", "kept.rb")
      FileUtils.mkdir_p(File.dirname(old_hook))
      File.write(old_hook, "class Kept; end\n")
      FileUtils.mkdir_p(File.join(bundle_dir("sample-memory-bundle"), "hooks"))
      File.symlink(old_hook, File.join(bundle_dir("sample-memory-bundle"), "hooks", "kept.rb"))
      old_hooks!("sample-memory-bundle", { "kept.rb" => { text: nil } })
      source_files = -> { Dir.glob(File.join(@root, "src", "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) } }
      before = source_files.call.to_h { |path| [path, File.binread(path)] }

      out, err, code = chi("install", "--dev", @hooks_src)

      expect([err, code]).to eq(["", 0])
      expect(out).to include("Up to date: identity.md", "Removed (chi no longer loads class-file bundle hooks): hooks/kept.rb")
      expect(out).not_to include("Copied to the trash first") # a link goes, never its target
      expect(Dir.exist?(File.join(bundle_dir("sample-memory-bundle"), "hooks"))).to be(false)
      with_sandbox_env do
        expect(record("sample-memory-bundle").hooks).to eq({})
      end
      expect(source_files.call.to_h { |path| [path, File.binread(path)] }).to eq(before)
    end

    it "checks every other bundle as before: an edited plugin of a normal install still mismatches" do
      other = File.join(@root, "src", "other")
      FileUtils.cp_r(File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"), other)
      File.write(File.join(other, "manifest.yml"), File.read(File.join(other, "manifest.yml")).sub("name: sample-plugin", "name: other"))
      expect(chi("install", "--dev", @plugin_src)[2]).to eq(0)
      expect(chi("install", other)[2]).to eq(0)

      File.write(File.join(bundle_dir("other"), "plugin", "plugin.rb"), "# edited\n")
      with_sandbox_env do
        expect(record("other")).to have_attributes(dev: false)
        expect(Samagotchi::InstalledBundles::Dir.new(name: "other").file_refusal(:plugin, "plugin.rb", record("other").plugin.sha256).text)
          .to include("differs")
      end
    end

    it "status shows it as dev with the source path, in the list and for NAME" do
      chi("install", "--dev", @plugin_src)
      source = File.realpath(@plugin_src)

      expect(chi("status")).to eq(["  sample-plugin v1.0.0 dev → #{source} scope=system files=0 plugin=plugin.rb issues=0\n", "", 0])
      out, = chi("status", "sample-plugin")
      expect(out.lines.first).to match(/\ABundle: sample-plugin v1\.0\.0 dev → #{Regexp.escape(source)} scope=system installed=\S+\n/)
      expect(out).to include("  Plugin: plugin.rb [ok]\n")
    end

    it "marks a moved dev source missing and uninstalls its dangling links without touching it" do
      chi("install", "--dev", @plugin_src)
      source = File.realpath(@plugin_src)
      moved = File.join(@root, "src", "moved-plugin")
      FileUtils.mv(@plugin_src, moved)
      source_files = -> { Dir.glob(File.join(moved, "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) } }
      before = source_files.call.to_h { |path| [path, File.binread(path)] }
      plugin = File.join(bundle_dir("sample-plugin"), "plugin", "plugin.rb")
      expect(File.symlink?(plugin)).to be(true)
      expect(File.exist?(plugin)).to be(false)

      expect(chi("status")[0].lines).to include(
        "  sample-plugin v1.0.0 dev → #{source} (missing) scope=system files=0 plugin=plugin.rb issues=1\n"
      )
      out, = chi("status", "sample-plugin")
      expect(out.lines.first).to include("dev → #{source} (missing)")

      _out, err, code = chi("uninstall", "sample-plugin")

      expect([err, code]).to eq(["", 0])
      expect(File.exist?(bundle_dir("sample-plugin"))).to be(false)
      expect(source_files.call.to_h { |path| [path, File.binread(path)] }).to eq(before)
    end

    it "refuses an upgrade of a dev bundle with a one-line hint, and a plain install over it (and --dev over a plain one)" do
      chi("install", "--dev", @plugin_src)
      hint = "Upgrade failed: sample-plugin is a dev install of #{File.realpath(@plugin_src)}: it follows its source already " \
             "(to leave dev mode: chi bundle uninstall sample-plugin, then chi bundle install without --dev)\n"
      expect(chi("upgrade", @plugin_src)).to eq(["", hint, 1])
      # Its name alone finds it, and the refusal is the Installer's own line.
      expect(chi("upgrade", "sample-plugin")).to eq(["", hint, 1])
      expect(Samagotchi::MemoryBundle::Installer.dev_install_line("sample-plugin", File.realpath(@plugin_src)))
        .to eq(hint.sub("Upgrade failed: ", "").chomp)
      expect(chi("install", @plugin_src)[1]).to start_with("Install failed: sample-plugin is a dev install")

      chi("install", @hooks_src)
      expect(chi("install", "--dev", @hooks_src)[1]).to start_with("Install failed: sample-memory-bundle is installed normally")
    end

    it "uninstalls the link and the record, never the files under PATH" do
      chi("install", "--dev", @plugin_src)
      chi("install", "--dev", @hooks_src)
      before = Dir.glob(File.join(@root, "src", "**", "*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }.to_h { |p| [p, File.read(p)] }

      expect(chi("uninstall", "sample-plugin")[2]).to eq(0)
      expect(chi("uninstall", "sample-memory-bundle", "--force")[2]).to eq(0)

      expect(Dir.exist?(bundle_dir("sample-plugin"))).to be(false)
      expect(Dir.exist?(bundle_dir("sample-memory-bundle"))).to be(false)
      after = Dir.glob(File.join(@root, "src", "**", "*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }.to_h { |p| [p, File.read(p)] }
      expect(after).to eq(before)
      expect(before.keys.size).to eq(4)
    end
  end

  # Base and current of each thing a bundle installs, whole-file.
  context "with a memory and a plugin to diff" do
    before do
      @root = self.class.sandbox
      src = self.class.make_bundle(File.join(@root, "src"), name: "demo", version: "1.0.0", content: "one\n")
      File.write(File.join(src, "plug.rb"), "# plugin\n")
      File.write(File.join(src, "manifest.yml"), <<~YAML, mode: "a")
        plugin:
          file: plug.rb
          sha256: sha256:#{Digest::SHA256.hexdigest("# plugin\n")}
      YAML
      chi("install", src)
      File.write(File.join(memories, "a.md"), "edited\n")
      File.write(File.join(memories, ".bundles", "demo", "plugin", "plug.rb"), "# edited plugin\n")
    end

    after { FileUtils.rm_rf(@root) }

    let(:memory_diff) { "=== a.md ===\n--- base (provenance) ---\none\n--- current (on-disk) ---\nedited\n" }
    let(:plugin_diff) do
      "=== plugin/plug.rb ===\n--- base (provenance) ---\n# plugin\n--- current (on-disk) ---\n# edited plugin\n" \
        "--- metadata: sha256=sha256:#{Digest::SHA256.hexdigest("# plugin\n")}\n"
    end

    it "prints all of them, each followed by a blank line" do
      expect(chi("diff", "demo")).to eq(["#{memory_diff}\n#{plugin_diff}\n", "", 0])
    end

    it "prints the one named: a memory, a plugin with or without its folder" do
      expect(chi("diff", "demo", "a.md")).to eq(["#{memory_diff}\n", "", 0])
      expect(chi("diff", "demo", "plug.rb")).to eq(["#{plugin_diff}\n", "", 0])
      expect(chi("diff", "demo", "plugin/plug.rb")).to eq(["#{plugin_diff}\n", "", 0])
      expect(chi("diff", "demo", "nope.md")).to eq(["=== nope.md ===\n(not found in bundle)\n\n", "", 0])
    end

    it "says so when a side is gone" do
      FileUtils.rm(File.join(memories, "a.md"))
      FileUtils.rm(File.join(memories, ".bundles", "demo", "bases", "a.md"))
      expect(chi("diff", "demo", "a.md")).to eq(
        ["=== a.md ===\n--- base (provenance) ---\n(no base)\n--- current (on-disk) ---\n(missing)\n\n", "", 0]
      )
    end
  end

  context "with a conflicting local edit" do
    before do
      @root = self.class.sandbox
      v1 = self.class.make_bundle(File.join(@root, "b1"), name: "demo", version: "1.0.0", content: "one\n")
      chi("install", v1)
      File.write(File.join(memories, "a.md"), "edited\n")
      # The next version, in the same dir (an upgrade from elsewhere also says "Source changes:").
      @v3 = self.class.make_bundle(v1, name: "demo", version: "3.0.0", content: "three\n")
    end

    after { FileUtils.rm_rf(@root) }

    let(:conflict_head) do
      "demo 1.0.0 → 3.0.0\na.md stays behind 3.0.0: missed 1 place (--force takes the bundle's version, your file copied to the trash first)\n" \
        "\n1 file stays behind: a.md\n"
    end

    it "keeps the edit and exits 2 on a non-tty stdin" do
      expect(chi("upgrade", @v3)).to eq([
        "#{conflict_head}Non-interactive terminal: the rest is upgraded. " \
        "--force takes the bundle's version, your file copied to the trash first; --agent in a TTY merges.\n", "", 2
      ])
      expect(File.read(File.join(memories, "a.md"))).to eq("edited\n")
    end

    it "keeps the edit and exits 2 with --no-agent" do
      expect(chi("upgrade", @v3, "--no-agent")).to eq([
        "#{conflict_head}The rest is upgraded. chi bundle diff demo FILE shows the base; " \
        "--force takes the bundle's version, your file copied to the trash first.\n", "", 2
      ])
    end

    context "once a file stays behind" do
      before { chi("upgrade", @v3) }

      it "says so per file in status, and counts it as an issue" do
        expect(chi("status", "demo")[0]).to include("  a.md: modified; stays behind 3.0.0: missed 1 place (chi bundle diff demo a.md)\n")
        expect(chi("status")[0]).to include("  demo v3.0.0 scope=system files=1 issues=1\n")
      end

      it "diff shows the bundle's new text after base and current" do
        out = chi("diff", "demo", "a.md")
        expect(out).to eq([
          "=== a.md ===\n--- base (provenance) ---\none\n--- current (on-disk) ---\nedited\n" \
          "--- incoming (the bundle's 3.0.0, which this file stays behind) ---\nthree\n\n", "", 0
        ])
      end

      it "diff says so when the saved incoming copy can't be read, and keeps the rest" do
        incoming = File.join(memories, ".bundles", "demo", "incoming", "a.md")
        FileUtils.rm(incoming)
        FileUtils.mkdir(incoming)
        expect(chi("diff", "demo", "a.md")[0]).to eq(
          "=== a.md ===\n--- base (provenance) ---\none\n--- current (on-disk) ---\nedited\n" \
          "--- incoming: the bundle's saved copy can't be read ---\n\n"
        )
      end

      it "says so in list" do
        expect(chi("list")[0]).to match(/^  demo .*\(1 file behind: chi bundle status demo\)$/)
      end

      it "stops once the file has the bundle's bytes, an edit alone being no issue" do
        File.write(File.join(memories, "a.md"), "three\n")

        expect(chi("status", "demo")[0]).to include("  a.md: modified\n")
        expect(chi("status")[0]).to include("  demo v3.0.0 scope=system files=1 issues=0\n")
        expect(chi("list")[0]).not_to include("behind")
      end

      it "reports a file it can't read, with no crash" do
        skip "root reads anything" if Process.uid.zero?
        path = File.join(memories, "a.md")
        File.chmod(0o000, path)
        begin
          expect(chi("status", "demo")[0]).to include("  a.md: unreadable; stays behind 3.0.0")
          expect(chi("status")[0]).to include("issues=1")
          expect(chi("list")[0]).to include("1 file behind")
        ensure
          File.chmod(0o644, path)
        end
      end
    end

    it "doesn't call a file ok while saying it stays behind" do
      manifest = File.join(memories, ".bundles", "demo", "manifest.json")
      File.write(File.join(memories, "a.md"), File.read(File.join(memories, ".bundles", "demo", "bases", "a.md")))
      raw = JSON.parse(File.read(manifest))
      raw["files"]["a.md"].merge!("conflict" => true, "incoming_sha" => "other")
      File.write(manifest, JSON.generate(raw))

      expect(chi("status", "demo")[0].lines.grep(/a\.md/).first).to start_with("  a.md: stays behind 1.0.0 (chi bundle diff demo a.md)")
    end

    it "words an older mark softly in status and list" do
      manifest = File.join(memories, ".bundles", "demo", "manifest.json")
      raw = JSON.parse(File.read(manifest))
      raw["files"]["a.md"]["conflict"] = true
      File.write(manifest, JSON.generate(raw))

      expect(chi("status", "demo")[0].lines.grep(/a\.md/).first).to start_with("  a.md: modified; may be behind 1.0.0: an older chi marked it, and the next upgrade checks it")
      expect(chi("list")[0]).to include("(1 file may be behind: chi bundle status demo)")
    end

    it "ends a merge's note with the output that printed it" do
      text = "# T\n\none\n\ntwo\n\nthree\n\nfour\n\nfive\n"
      File.write(File.join(memories, ".bundles", "demo", "bases", "a.md"), text)
      File.write(File.join(memories, "a.md"), text.sub("one", "mine"))
      newer = self.class.make_bundle(File.join(@root, "newer"), name: "demo", version: "4.0.0", content: text.sub("five", "new five"))

      expect(chi("upgrade", newer, "--dry-run")[0]).to include("would merge 4.0.0 into your a.md")
      expect(chi("upgrade", newer)[0]).to include("merged 4.0.0 into your a.md")
      expect(JSON.parse(File.read(File.join(memories, ".bundles", "demo", "manifest.json")))["files"]["a.md"]).not_to have_key("merged_version")
    end

    it "shows a merge's note in status, with the old copy's dir" do
      manifest = File.join(memories, ".bundles", "demo", "manifest.json")
      raw = JSON.parse(File.read(manifest))
      raw["files"]["a.md"].merge!("merged_version" => "1.0.0", "merged_at" => "2026-11-05T10:00:00Z", "merged_trash" => "/the/trash")
      File.write(manifest, JSON.generate(raw))

      expect(chi("status", "demo")[0]).to match(%r{  a\.md: modified; merged 1\.0\.0 into your a\.md on \S+ \S+ \(old copy in /the/trash\)\n})
    end

    it "counts a file it can't read as an issue, marked or not" do
      skip "root reads anything" if Process.uid.zero?
      path = File.join(memories, "a.md")
      File.chmod(0o000, path)
      begin
        expect(chi("status")[0]).to include("issues=1")
        expect(chi("status", "demo")[0]).to include("  a.md: unreadable\n")
      ensure
        File.chmod(0o644, path)
      end
    end

    it "doesn't count an edit the bundle has no change for as an issue" do
      expect(chi("status", "demo")[0]).to include("  a.md: modified\n")
      expect(chi("status")[0]).to include("  demo v1.0.0 scope=system files=1 issues=0\n")
    end

    it "takes the bundle's version with --force" do
      out, err, code = chi("upgrade", @v3, "--force")

      trash = Regexp.escape(File.join(memories, ".bundles", ".trash"))
      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{\Ademo 1\.0\.0 → 3\.0\.0\nInstalled: a\.md\nCopied to the trash first: a\.md \(#{trash}/demo-\d{8}-\d{6}\)\n#{Regexp.escape(provenance_line("demo"))}\z})
      expect(File.read(File.join(memories, "a.md"))).to eq("three\n")
      expect(chi("trash")[0]).to include("demo-")
      expect(File.read(Dir.glob(File.join(memories, ".bundles", ".trash", "demo-*", "a.md")).first)).to eq("edited\n")
    end
  end

  context "with a record an older chi installed with hooks, and a plugin bundle" do
    before(:context) do
      @root = sandbox_root = self.class.sandbox
      self.class.run_in(sandbox_root, "install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      self.class.run_in(sandbox_root, "install", File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"))
      old_hooks!("sample-memory-bundle")
    end

    after(:context) { FileUtils.rm_rf(@root) }

    it "status lists both" do
      expect(chi("status")).to eq([
        "  sample-memory-bundle v1.0.0 scope=system files=1 issues=0\n  " \
        "sample-plugin v1.0.0 scope=system files=0 plugin=plugin.rb issues=0\n", "", 0
      ])
    end

    it "status NAME shows files and trust, not the record's hooks" do
      out, err, code = chi("status", "sample-memory-bundle")

      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\ABundle: sample-memory-bundle v1\.0\.0 scope=system installed=\S+\n/)
      expect(out.lines.drop(1).join).to eq(<<~TEXT)
        Target: #{memories}
          identity.md: ok
          Manifest: [kept]
          trust_level: reviewed
      TEXT
    end

    it "status NAME shows a plugin" do
      out, err, code = chi("status", "sample-plugin")

      expect([err, code]).to eq(["", 0])
      expect(out.lines.drop(1).join).to eq("Target: #{memories}\n  Manifest: [kept]\n  trust_level: reviewed\n  Plugin: plugin.rb [ok]\n    requires_chi: >= 0.1.28\n")
    end

    it "status NAME lists the rules and scripts, an edited one marked, and diff names it by sha" do
      src = File.join(@root, "src", "assets")
      FileUtils.mkdir_p(File.join(src, "guardrails"))
      FileUtils.mkdir_p(File.join(src, "scripts"))
      File.write(File.join(src, "guardrails", "r.yml"), "rules: []\n")
      File.write(File.join(src, "guardrails", "n.yml"), "rules: []\n")
      File.write(File.join(src, "scripts", "s.sh"), "#!/bin/sh\n")
      File.write(File.join(src, "manifest.yml"), YAML.dump("name" => "assets", "version" => "1.0.0", "scope" => "system",
                                                           "scripts" => { "s.sh" => "" }))
      expect(chi("install", src)[2]).to eq(0)
      dir = File.join(memories, ".bundles", "assets")
      record_path = File.join(dir, "manifest.json")
      record = JSON.parse(File.read(record_path))
      record.fetch("guardrails")["n.yml"] = nil
      File.write(record_path, JSON.generate(record))
      File.write(File.join(dir, "guardrails", "r.yml"), "rules: [mine]\n")
      File.delete(File.join(dir, "scripts", "s.sh"))

      out, = chi("status", "assets")
      expect(out).to include("  Rules (2):\n    n.yml [unrecorded] (no sha256 recorded: not loaded; reinstall the bundle)\n    " \
                             "r.yml [modified] (edited after install: not loaded; reinstall the bundle)\n  " \
                             "Scripts (1):\n    s.sh [missing]\n")
      expect(chi("status")[0].lines.grep(/assets/)).to eq(["  assets v1.0.0 scope=system files=0 issues=3\n"])
      diff, = chi("diff", "assets")
      expect(diff).to include("=== guardrails/r.yml ===\n--- recorded sha256=#{Digest::SHA256.hexdigest("rules: []\n")} " \
                              "current sha256=#{Digest::SHA256.hexdigest("rules: [mine]\n")} (edited after install")
      expect(diff).not_to include("scripts/s.sh")
    ensure
      chi("uninstall", "assets")
    end

    it "list refuses an extra argument and lists with none" do
      expect(chi("list", "extra")).to eq(["", "chi bundle list takes no arguments (unexpected extra)\n", 2])

      out, err, code = chi("list")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("sample-memory-bundle")
    end

    it "status refuses a second argument and still takes one bundle" do
      expect(chi("status", "sample-plugin", "extra")).to eq(
        ["", "chi bundle status takes at most one bundle (unexpected extra)\n", 2]
      )

      out, err, code = chi("status", "sample-plugin")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("Bundle: sample-plugin")
      expect(chi("status").last).to eq(0)
    end

    it "diff refuses a third argument and still takes bundle and file" do
      expect(chi("diff", "sample-memory-bundle", "identity.md", "extra")).to eq(
        ["", "chi bundle diff takes at most two arguments (unexpected extra)\n", 2]
      )

      out, err, code = chi("diff", "sample-memory-bundle", "identity.md")
      expect([err, code]).to eq(["", 0])
      expect(out).to include("=== identity.md ===")
      expect(chi("diff", "sample-memory-bundle").last).to eq(0)
    end

    it "status, diff and list take --help and refuse any other --flag (exit 2), never reading its value as the name" do
      expect(chi("status", "--format", "json")).to eq(["", "Unknown bundle status flag: --format\n", 2])
      expect(chi("status", "--scope", "project", "sample-plugin")).to eq(["", "Unknown bundle status flag: --scope\n", 2])
      expect(chi("diff", "sample-memory-bundle", "--stat")).to eq(["", "Unknown bundle diff flag: --stat\n", 2])
      expect(chi("list", "--format", "json")).to eq(["", "Unknown bundle list flag: --format\n", 2])
      expect(chi("status", "--help")).to eq(["#{Samagotchi::BundleCommand::STATUS_HELP}\n", "", 0])
      expect(chi("diff", "--help")).to eq(["#{Samagotchi::BundleCommand::DIFF_HELP}\n", "", 0])
      expect(chi("list", "--help")).to eq(["#{Samagotchi::BundleCommand::LIST_HELP}\n", "", 0])
      expect(chi("status", "sample-plugin").last).to eq(0)
    end

    it "diff shows every file, one file, and an unknown file: an older chi's hook is none of the bundle's" do
      identity = File.read(File.join(BUNDLE_FIXTURES, "sample_memory_bundle", "identity.md"))
      identity_block = "=== identity.md ===\n--- base (provenance) ---\n#{identity}--- current (on-disk) ---\n#{identity}\n"

      expect(chi("diff", "sample-memory-bundle")).to eq([identity_block, "", 0])
      expect(chi("diff", "sample-memory-bundle", "identity.md")).to eq([identity_block, "", 0])
      expect(chi("diff", "sample-memory-bundle", "guardrails.rb")).to eq(["=== guardrails.rb ===\n(not found in bundle)\n\n", "", 0])
      expect(chi("diff", "sample-memory-bundle", "nope.md")).to eq(["=== nope.md ===\n(not found in bundle)\n\n", "", 0])
    end

    it "diff shows a plugin" do
      plugin = File.read(File.join(BUNDLE_FIXTURES, "sample_plugin_bundle", "plugin.rb"))
      out, err, code = chi("diff", "sample-plugin")

      expect([err, code]).to eq(["", 0])
      expect(out).to match(%r{\A=== plugin/plugin\.rb ===\n--- base \(provenance\) ---\n#{Regexp.escape(plugin)}--- current \(on-disk\) ---\n#{Regexp.escape(plugin)}--- metadata: sha256=\S+ requires_chi=>= 0\.1\.28\n\n\z})
    end
  end

  context "with a bundle's manifest.yml as an older chi left it" do
    before do
      @root = self.class.sandbox
      chi("install", source)
    end

    after { FileUtils.rm_rf(@root) }

    let(:source) { self.class.make_bundle(File.join(@root, "b"), name: "demo", version: "1.0.0", content: "one\n") }
    let(:bundle_dir) { File.join(memories, ".bundles", "demo") }
    let(:mjson) { File.join(bundle_dir, "manifest.json") }

    def edit_record = File.write(mjson, JSON.generate(yield(JSON.parse(File.read(mjson)))))
    def manifest_line = chi("status", "demo")[0].lines.grep(/\A  Manifest:/).join

    it "says kept for a manifest this chi installed" do
      expect(manifest_line).to eq("  Manifest: [kept]\n")
    end

    it "says a legacy record's chi update keeps it from its folder, or names upgrade for a git one" do
      FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
      edit_record { |raw| raw.except("manifest_sha", "installed_by") }
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi update keeps it from #{source}\n")
      edit_record { |raw| raw.merge("source" => "https://example.invalid/demo") }
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi bundle upgrade demo reads it again from https://example.invalid/demo\n")
    end

    it "says why chi update wouldn't keep it from a folder that isn't what's installed" do
      FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
      edit_record { |raw| raw.except("manifest_sha", "installed_by") }
      File.write(File.join(source, "manifest.yml"), File.read(File.join(source, "manifest.yml")).sub("version: 1.0.0", "version: 2.0.0"))
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi bundle upgrade demo reads it again from #{source} (#{source} has demo 2.0.0, not 1.0.0)\n")
    end

    it "says chi update tries an archive, without extracting it here" do
      FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
      zip = File.join(@root, "demo.zip")
      File.write(zip, "not read by status")
      edit_record { |raw| raw.except("manifest_sha", "installed_by").merge("source" => zip) }
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi update tries to keep it from #{zip}\n")
    end

    it "promises nothing of chi update for a profile chi doesn't ship" do
      FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
      edit_record { |raw| raw.except("manifest_sha", "installed_by").merge("includes" => []) }
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi bundle upgrade demo reads it again from #{source}\n")
    end

    it "says a stale record's file may be an earlier version's" do
      edit_record { |raw| raw.except("manifest_sha", "installed_by").merge("source" => "https://example.invalid/demo") }
      expect(manifest_line).to eq("  Manifest: [from the install record] an older chi rewrote its record after the install, so its " \
                                  "manifest.yml may be an earlier version's: chi bundle upgrade demo reads it again from https://example.invalid/demo\n")
    end

    it "says a recorded kept file that is gone is gone, and a dev record's command is its install --dev" do
      FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
      expect(manifest_line).to eq("  Manifest: [from the install record] its kept manifest.yml is gone, so chi reads the install record: " \
                                  "chi update keeps it from #{source}\n")
      edit_record { |raw| raw.except("manifest_sha", "installed_by").merge("dev" => true) }
      expect(manifest_line).to eq("  Manifest: [from the install record] installed by an older chi, which didn't keep its manifest: " \
                                  "chi bundle install --dev #{source}\n")
    end

    it "says an edited one isn't read" do
      File.write(File.join(bundle_dir, "manifest.yml"), "#{File.read(File.join(bundle_dir, "manifest.yml"))}# mine\n")
      expect(manifest_line).to eq("  Manifest: [from the install record] manifest.yml changed since it was installed, so chi reads the " \
                                  "install record (chi bundle upgrade demo)\n")
    end

    it "names the keys a kept manifest uses that came after the chi that installed it" do
      File.write(File.join(bundle_dir, "manifest.yml"), "#{File.read(File.join(bundle_dir, "manifest.yml"))}settings: [limit]\n")
      edit_record do |raw|
        raw.merge("installed_by" => "0.142.0", "manifest_sha" => "sha256:#{Digest::SHA256.file(File.join(bundle_dir, "manifest.yml")).hexdigest}")
      end
      expect(manifest_line).to eq("  Manifest: [kept] installed by chi 0.142.0, which didn't act on settings: (0.143.0): " \
                                  "chi bundle upgrade demo\n")
      edit_record { |raw| raw.merge("installed_by" => "0.143.0") }
      expect(manifest_line).to eq("  Manifest: [kept]\n")
    end
  end

  # A scope only a newer chi knows (read after a downgrade), or a hand edit.
  context "with a bundle whose provenance names a scope this chi doesn't know" do
    before(:context) do
      @root = self.class.sandbox
      self.class.run_in(@root, "install", self.class.make_bundle(File.join(@root, "b"), name: "demo", version: "1.0.0", content: "one\n"))
      mjson = File.join(@root, "cfg", "samagotchi", "memories", ".bundles", "demo", "manifest.json")
      File.write(mjson, JSON.generate(JSON.parse(File.read(mjson)).merge("scope" => "team")))
    end

    after(:context) { FileUtils.rm_rf(@root) }

    it "status NAME shows the scope as unknown and checks no file" do
      out, err, code = chi("status", "demo")

      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\ABundle: demo v1\.0\.0 scope=team \(unknown\) installed=\S+\n/)
      expect(out.lines.drop(1).join).to eq(<<~TEXT)
        Target: (unknown scope: this chi can't resolve it; upgrade chi or reinstall the bundle)
          a.md: unchecked
          Manifest: [kept]
          trust_level: experimental
      TEXT
    end

    it "status counts the unknown scope as one issue, not its files as missing" do
      expect(chi("status")).to eq(["  demo v1.0.0 scope=team (unknown) files=1 issues=1\n", "", 0])
    end

    it "diff refuses it" do
      expect(chi("diff", "demo")).to eq(["", "Bundle 'demo': invalid scope: team\n", 1])
    end
  end

  context "with a bundle this chi is too old for" do
    before(:context) do
      @root = self.class.sandbox
      src = File.join(@root, "src")
      FileUtils.cp_r(File.join(BUNDLE_FIXTURES, "sample_memory_bundle"), src)
      File.write(File.join(src, "manifest.yml"), "#{File.read(File.join(src, "manifest.yml"))}requires_chi: \">= 99.0\"\n")
      @refused = self.class.run_in(@root, "install", src)
      # What the refused run left behind, before --force installs it.
      @left_after_refusal = Dir.glob(File.join(@root, "cfg", "samagotchi", "memories", "**", "*"), File::FNM_DOTMATCH)
                             .select { |path| File.file?(path) }
      @install = self.class.run_in(@root, "install", src, "--force")
    end

    after(:context) { FileUtils.rm_rf(@root) }

    let(:failure) { "it requires chi >= 99.0 (this is chi #{Samagotchi::VERSION})" }

    it "refuses install without --force, and writes nothing" do
      out, err, code = @refused
      expect([out, err, code]).to eq(
        ["", "Install failed: sample-memory-bundle can't be installed: #{failure} " \
             "(chi update, or --force to install it anyway)\n", 1]
      )
      expect(@left_after_refusal).to eq([])
    end

    it "installs with --force" do
      _out, err, code = @install
      expect([err, code]).to eq(["", 0])
      expect(chi("status")[0]).to eq("  sample-memory-bundle v1.0.0 scope=system files=1 issues=0\n")
    end
  end

  context "with a plugin bundle this chi is too old for" do
    before(:context) do
      @root = self.class.sandbox
      src = File.join(@root, "src")
      FileUtils.cp_r(File.join(BUNDLE_FIXTURES, "sample_plugin_bundle"), src)
      File.write(File.join(src, "manifest.yml"), "#{File.read(File.join(src, "manifest.yml"))}requires_chi: \">= 99.0\"\n")
      @install = self.class.run_in(@root, "install", src, "--force")
    end

    after(:context) { FileUtils.rm_rf(@root) }

    it "says the plugin won't load on this chi, not that it loads at the next start" do
      _out, err, code = @install
      expect([err, code]).to eq(["", 0])
      expect(@install[0]).to include(
        "Plugin: plugin.rb (won't load on this chi: it requires chi >= 99.0 (this is chi #{Samagotchi::VERSION}))\n"
      )
    end
  end

  context "trash subcommand" do
    before { @root = self.class.sandbox }
    after { FileUtils.rm_rf(@root) }

    it "prints usage error for --dry-run without --empty" do
      _, err, code = chi("trash", "--dry-run")
      expect([err, code]).to eq(["Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]\n", 2])
    end

    it "prints usage error for --older-than without --empty" do
      _, err, code = chi("trash", "--older-than", "7")
      expect([err, code]).to eq(["Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]\n", 2])
    end

    it "prints usage error for --older-than with bad value" do
      _, err, code = chi("trash", "--empty", "--older-than", "abc")
      expect([err, code]).to eq(["Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]\n", 2])
    end

    it "prints usage error for --older-than with 0" do
      _, err, code = chi("trash", "--empty", "--older-than", "0")
      expect([err, code]).to eq(["Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]\n", 2])
    end

    it "prints empty message when trash is empty" do
      out, _, code = chi("trash")
      expect([out, code]).to eq(["The bundle trash is empty.\n", 0])
    end

    it "lists trash entries after uninstall" do
      chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      chi("uninstall", "sample-memory-bundle")

      out, err, code = chi("trash")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\A  sample-memory-bundle-\d{8}-\d{6}  \d+ file  \d+ B  just now\n\nEmpty it with: chi bundle trash --empty \[--older-than DAYS\]\n\z/)
    end

    it "--empty deletes all trash folders" do
      chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      chi("uninstall", "sample-memory-bundle")

      out, err, code = chi("trash", "--empty")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\ADeleted \d+ folder \(1 file\) from the trash\.\n\z/)
      expect(Dir.glob(File.join(memories, ".bundles", ".trash", "**", "*"))).to eq([])
    end

    it "--empty --dry-run prints what would be deleted" do
      chi("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))
      chi("uninstall", "sample-memory-bundle")

      out, err, code = chi("trash", "--empty", "--dry-run")
      expect([err, code]).to eq(["", 0])
      expect(out).to match(/\AWould delete: sample-memory-bundle-\d{8}-\d{6}/)
      # Trash should still exist
      expect(Dir.glob(File.join(memories, ".bundles", ".trash", "*"))).not_to be_empty
    end
  end

  # The shared mechanism, once each, through the real executable: bin/chi
  # dispatches "bundle" with the rest of argv, prints on the right stream,
  # exits with the command's status (0, a usage error's 2, a failure's 1),
  # and finds the config and state folders from XDG_* in its environment.
  context "through bin/chi" do
    before { @root = self.class.sandbox }
    after { FileUtils.rm_rf(@root) }

    def spawn(*args) = self.class.spawn_in(@root, *args)

    it "prints the usage (exit 0) and refuses a missing source (exit 2)" do
      expect(spawn("--help")).to eq([TOP_USAGE, "", 0])
      expect(spawn("install")).to eq(["", "Usage: chi bundle install <source> [--scope system|project] [--force]\n", 2])
    end

    it "installs into XDG_CONFIG_HOME, status reads it back, and a failure exits 1" do
      expect(spawn("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle")))
        .to eq(["sample-memory-bundle 1.0.0\nInstalled: identity.md\n#{provenance_line("sample-memory-bundle")}", "", 0])
      expect(spawn("status")).to eq(["  sample-memory-bundle v1.0.0 scope=system files=1 issues=0\n", "", 0])
      expect(spawn("uninstall", "nope")).to eq(["", "Uninstall failed: Bundle 'nope' is not installed\n", 1])
    end

    it "reports a newer record format on the status row without a traceback" do
      expect(spawn("install", File.join(BUNDLE_FIXTURES, "sample_memory_bundle"))[2]).to eq(0)
      record_path = File.join(@root, "cfg", "samagotchi", "memories", ".bundles", "sample-memory-bundle", "manifest.json")
      record = JSON.parse(File.read(record_path)).merge("record_format" => 2).except("manifest_sha")
      File.write(record_path, JSON.generate(record))
      FileUtils.rm_f(File.join(File.dirname(record_path), "manifest.yml"))

      stdout, stderr, status = spawn("status", "sample-memory-bundle")

      expect(status).to eq(0)
      expect(stdout).to include("Manifest: [from the install record]", "manifest.json record_format 2 is newer than supported 1")
      expect(stdout.scan("record_format 2").size).to eq(1)
      expect(stderr).to be_empty
    end
  end
end
