# frozen_string_literal: true

require "spec_helper"
require_relative "support/worker_fixtures"
require_relative "support/fake_provider_server"
require_relative "support/legacy_hooks_record"
require "socket"
require "stringio"
require "tmpdir"
require "yaml"
require "digest"
require "samagotchi/memory_bundle/shas"
require "samagotchi/update_command"
require "samagotchi/update_lock"
require "samagotchi/web/running"
# Loaded here: the stub_const below would otherwise invent the constant, and the
# file's require, once used up, never brings the real one back for later examples.
require "samagotchi/bundle_command/installed_check"
require "samagotchi/bundle_command"

RSpec.describe Samagotchi::UpdateCommand do
  include WorkerFixtures

  # Real localhost HTTP (the chi web probe): other suites may enable WebMock.
  around { |example| FakeProviderServer.without_webmock { example.run } }

  let(:tmp) { Dir.mktmpdir("update-command") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:state_dir) { File.join(tmp, "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:shipped) { Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR }
  let(:plugin_fixture) { File.expand_path("fixtures/bundles/plugin-only", __dir__) }
  let(:plugin_shipped) do
    File.join(tmp, "plugin-gem", "lib", "samagotchi", "bundles").tap do |root|
      FileUtils.mkdir_p(root)
      FileUtils.cp_r(plugin_fixture, root)
    end
  end
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:gem_spec) { Gem::Specification.new { |s| s.name = "samagotchi"; s.version = Samagotchi::VERSION } }
  let(:servers) { [] }
  # A port nothing listens on: never the user's real chi web.
  let(:closed_port) { TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } } }
  let(:web) { ["127.0.0.1", closed_port] }
  let(:helper) { Samagotchi::HelperLaunch.new(env: { "HOME" => tmp }) }
  let(:helper_child) { ->(argv) { raise "the helper's bundle must not run: #{argv}" } }
  let(:supported) { false }
  # rubygems says this chi is the newest; never the network.
  let(:fetcher) { -> { JSON.generate(version: Samagotchi::VERSION) } }
  let(:gem_runner) { double("runner", run: ["Successfully installed samagotchi\n", true]) }
  let(:gem_update) { Samagotchi::GemUpdate.new(env: {}, fetcher: fetcher, runner: gem_runner, gem_bin: "/rb/bin/gem") }
  let(:execs) { [] }
  let(:bundler) { false }
  # No chi home unless a spec gives one; never a first record from the suite's Ruby.
  let(:chi_home) { double("ChiHome", current: nil, record_first!: nil) }
  # No git host is asked, but in the examples about that.
  let(:remote_tags) { instance_double(Samagotchi::MemoryBundle::RemoteTags, newer: nil) }

  around { |example| with_config_home(File.join(tmp, "config")) { example.run } }

  before { allow(Samagotchi::MemoryBundle::RemoteTags).to receive(:new).and_return(remote_tags) }

  after do
    servers.each(&:close)
    FileUtils.remove_entry(tmp)
  end

  def run(*argv, gem_spec: self.gem_spec, **options)
    out.truncate(0)
    out.rewind
    described_class.new(argv, stdout: out, stderr: err, gem_spec: gem_spec, helper: helper, helper_child: helper_child,
                              supported: supported, state_dir: state_dir, web: web, gem_update: gem_update,
                              exec: ->(argv) { execs << argv }, bundler: bundler, home: chi_home, **options).run
  end

  # A bundle as an older gem shipped it, installed from its own shipped dir.
  def install_old_shipped(name, version: "0.0.1", from: shipped)
    dest = File.join(tmp, "gems", "samagotchi-0.0.1", "lib", "samagotchi", "bundles", name)
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp_r(File.join(from, name), dest)
    data = YAML.load_file(File.join(dest, "manifest.yml")).merge("version" => version)
    File.write(File.join(dest, "manifest.yml"), YAML.dump(data))
    Samagotchi::MemoryBundle::Installer.new(source: dest, name: name, scope: "system", strict: true,
                                            shipped_dir: File.dirname(dest)).run
  end

  def install_old_plugin(version: "0.0.1")
    install_old_shipped("plugin-only", version: version, from: File.dirname(plugin_fixture))
  end

  def install_old_participants(version: "0.0.1")
    install_old_shipped("participants", version: version)
  end

  def version_of(name) = Samagotchi::MemoryBundle::Provenance.new(name: name).read[:version]
  def run_plugin(*argv, **options) = run(*argv, shipped_dir: plugin_shipped, **options)
  def line(component) = out.string.lines.find { |l| l.start_with?("#{component} ") }.to_s.rstrip

  it "refuses from a checkout, without touching anything" do
    expect(run(gem_spec: nil)).to eq(1)
    expect(err.string).to include("running from a checkout", "git pull, or chi bundle upgrade NAME")
    expect(Dir.exist?(system_dir)).to be(false)
  end

  it "refuses an unknown option with usage" do
    expect(run("--frob")).to eq(2)
    expect(err.string).to include("unknown option --frob", "Usage: chi update")
  end

  it "refuses a target that isn't newer than the running chi" do
    expect(gem_runner).not_to receive(:run)
    expect(run("--to", Samagotchi::VERSION)).to eq(1)
    expect(err.string).to include("chi update: #{Samagotchi::VERSION} is not newer than the running chi")
  end

  it "installs exactly the requested gem version" do
    target = Gem::Version.new(Samagotchi::VERSION).bump.to_s + ".1"
    expect(gem_runner).to receive(:run).with(["/rb/bin/gem", "install", "samagotchi", "--no-document", "-v", target])
                                       .and_return(["Successfully installed\n", true])
    expect(run("--to", target, "--no-bundles", "--no-desktop")).to eq(0)
    expect(execs.last).to include("update", "--no-gem", "--gem-from", Samagotchi::VERSION)
  end

  it "fails a --to whose gem install is off: an exact version that wasn't installed is no success" do
    target = Gem::Version.new(Samagotchi::VERSION).bump.to_s + ".1"
    expect(gem_runner).not_to receive(:run)
    expect(run("--to", target, "--json", "--no-gem", "--no-bundles", "--no-desktop")).to eq(1)
    expect(JSON.parse(out.string).first).to include("component" => "chi (gem)", "failed" => true,
                                                    "status" => "failed (skipped: --no-gem)")
  end

  it "prints JSON rows with kept files and sends progress to stderr" do
    expect(run("--json", "--no-gem", "--no-bundles", "--no-desktop")).to eq(0)

    rows = JSON.parse(out.string)
    expect(rows).to be_an(Array)
    expect(rows).to all(include("component", "from", "to", "status", "failed", "kept"))
    expect(rows.map { |row| row["component"] }).to include("chi (gem)", "system bundle")
    expect(rows.find { |row| row["component"] == "system bundle" }["kept"]).to eq([])
    expect(out.string.lines.length).to eq(1)
    expect(err.string).to be_empty
  end

  it "dry-runs, updates, then says everything is up to date" do
    Samagotchi::MemoryBundle::SystemBundle.sync
    install_old_participants

    expect(run("--dry-run")).to eq(0)
    expect(out.string.lines.first).to match(/\Acomponent\s+from\s+to\s+status/)
    expect(line("participants")).to match(/\Aparticipants\s+0\.0\.1\s+#{Regexp.escape(YAML.load_file(File.join(shipped, "participants", "manifest.yml"))["version"])}\s+would update\z/)
    expect(line("system bundle")).to match(/up to date\z/)
    expect(out.string).to include("Also shipped, not installed: check-in, core (loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap), dev (known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop)",
                                  "(dry run: nothing was changed)")
    expect(version_of("participants")).to eq("0.0.1")

    expect(run).to eq(0)
    expect(line("participants")).to match(/\s+updated\z/)
    expect(out.string).to end_with("done\n")
    expect(version_of("participants")).not_to eq("0.0.1")

    expect(run).to eq(0)
    expect(line("participants")).to match(/\Aparticipants\s+\S+\s+up to date\z/)
    expect(out.string).to end_with("everything is up to date\n")
  end

  it "names a memory file a shipped bundle adds in the dry-run row" do
    root = File.join(tmp, "new", "lib", "samagotchi", "bundles")
    old_source = File.join(tmp, "old", "lib", "samagotchi", "bundles", "demo")
    write_bundle = lambda do |dir, version, files|
      FileUtils.mkdir_p(dir)
      files.each { |name, text| File.write(File.join(dir, name), text) }
      checksums = files.to_h { |name, text| [name, "sha256:#{Digest::SHA256.hexdigest(text)}"] }
      File.write(File.join(dir, "manifest.yml"),
                 YAML.dump("name" => "demo", "version" => version, "scope" => "system", "files" => checksums))
    end
    write_bundle.call(old_source, "1.0.0", { "old.md" => "# Old\n" })
    write_bundle.call(File.join(root, "demo"), "2.0.0", { "old.md" => "# Old\n", "new.md" => "# Added\n" })
    Samagotchi::MemoryBundle::Installer.new(source: old_source, name: "demo", scope: "system", strict: true).run

    command = described_class.new(["--dry-run", "--no-gem"], stdout: out, stderr: err, gem_spec: gem_spec,
                                  helper: helper, helper_child: helper_child, supported: supported, state_dir: state_dir,
                                  web: web, gem_update: gem_update, exec: ->(argv) { execs << argv }, bundler: bundler,
                                  shipped_dir: root, home: chi_home)

    expect(command.run).to eq(0)
    expect(line("demo")).to match(/\Ademo\s+1\.0\.0\s+2\.0\.0\s+would update \(\+ new\.md\)\z/)
    expect(File.exist?(File.join(system_dir, "new.md"))).to be(false)
  end

  it "installs a bundle new to an installed profile and says so on its row" do
    root = File.join(tmp, "new", "lib", "samagotchi", "bundles")
    FileUtils.mkdir_p(root)
    %w[loop-guard guardrails].each { |m| FileUtils.cp_r(File.join(shipped, m), root) }
    FileUtils.cp_r(plugin_fixture, root)
    core = File.join(root, "core")
    FileUtils.mkdir_p(core)
    write_core = lambda do |version, includes|
      File.write(File.join(core, "manifest.yml"), YAML.dump("name" => "core", "version" => version, "includes" => includes))
    end
    write_core.call("0.1.0", %w[loop-guard])
    Samagotchi::MemoryBundle::Profile.install(core, shipped_dir: root)
    write_core.call("0.2.0", %w[loop-guard plugin-only guardrails])
    # A memory file of a new member the user already has: kept, and said so.
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    File.write(File.join(Samagotchi::MemoryPaths.system_dir, "guardrails.md"), "mine\n")

    command = lambda do |*argv|
      out.truncate(0)
      out.rewind
      described_class.new(argv, stdout: out, stderr: err, gem_spec: gem_spec, helper: helper, helper_child: helper_child,
                                supported: supported, state_dir: state_dir, web: web, gem_update: gem_update,
                                exec: ->(a) { execs << a }, bundler: bundler, shipped_dir: root).run
    end
    expect(command.call("--dry-run", "--no-gem")).to eq(0)
    expect(line("core")).to match(/\Acore\s+0\.1\.0\s+0\.2\.0\s+would update \(\+ plugin-only, guardrails\)\z/)
    expect(command.call("--no-gem")).to eq(0)
    kept = Samagotchi::MemoryBundle::Profile.kept_own_line("guardrails", "guardrails.md")
    expect(line("core")).to match(/\s+updated \(\+ plugin-only, guardrails; #{Regexp.escape(kept)}\)\z/)
    expect(Samagotchi::MemoryBundle::Provenance.new(name: "plugin-only").read[:source]).to eq(File.join(root, "plugin-only"))
  end

  it "installs a missing system bundle" do
    expect(run).to eq(0)
    expect(line("system bundle")).to match(/\s+#{Regexp.escape(Samagotchi::VERSION)}\s+installed\z/)
  end

  it "reports a newer system-bundle record format on chi update's row without a traceback" do
    name = Samagotchi::MemoryBundle::SystemBundle::BUNDLE_NAME
    provenance = Samagotchi::MemoryBundle::Provenance.new(name: name)
    provenance.write(files: {}, scope: "system", version: "999.0.0", source_path: shipped)
    record_path = File.join(provenance.bundle_dir, "manifest.json")
    record = JSON.parse(File.read(record_path)).merge(
      "record_format" => 2,
      "files" => { "identity.md" => { "merged_version" => "1.0.0", "merged_at" => "2026-11-05T10:00:00Z" } }
    )
    File.write(record_path, JSON.generate(record))

    expect(run("--no-gem", "--no-bundles", "--no-desktop")).to eq(0)

    expect(line("system bundle")).to include(
      "manifest.json record_format 2 is newer than supported 1; update chi before writing it"
    )
    expect(line("system bundle").scan("record_format 2").size).to eq(1)
    expect(err.string).to be_empty
  end

  it "keeps the edited files on the row as well as in its status" do
    fixture = File.expand_path("fixtures/bundles/answer-note", __dir__)
    noted = File.join(tmp, "noted-gem", "lib", "samagotchi", "bundles")
    source = File.join(tmp, "gems", "samagotchi-0.0.1", "lib", "samagotchi", "bundles", "answer-note")
    [noted, File.dirname(source)].each do |dir|
      FileUtils.mkdir_p(dir)
      FileUtils.cp_r(fixture, dir)
    end
    manifest_path = File.join(source, "manifest.yml")
    manifest = YAML.load_file(manifest_path)
    manifest["version"] = "0.0.1"
    manifest["files"].each_key do |file|
      content = "old words\n"
      File.write(File.join(source, file), content)
      manifest["files"][file] = "sha256:#{Digest::SHA256.hexdigest(content)}"
    end
    File.write(manifest_path, YAML.dump(manifest))
    Samagotchi::MemoryBundle::Installer.new(source: source, name: "answer-note", scope: "system", strict: true,
                                            shipped_dir: File.dirname(source)).run
    edited = File.join(system_dir, "answer_note.md")
    File.write(edited, "old words\nmy note\n")

    command = described_class.new(["--no-gem"], stdout: out, stderr: err, gem_spec: gem_spec,
                                  helper: helper, helper_child: helper_child, supported: supported, state_dir: state_dir,
                                  web: web, gem_update: gem_update, shipped_dir: noted, exec: ->(argv) { execs << argv }, bundler: bundler)
    rows = nil
    printer = command.method(:print_table)
    allow(command).to receive(:print_table) { |printed| rows = printed; printer.call(printed) }

    expect(command.run).to eq(0)
    row = rows.find { |candidate| candidate.component == "answer-note" }
    expect(row.kept).to eq(["answer_note.md"])
    expect(row.status).to include("answer_note.md stays behind").and include("chi bundle diff answer-note answer_note.md")
  end

  it "names merged files in the system bundle's row" do
    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(
      from: "1", to: "2", status: :updated, merged: ["identity.md"], behind: [], warnings: [],
      trash_copy: "Copied to the trash first: identity.md (/t)"
    )
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:sync).and_return(result)
    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:system_bundle_row)

    expect(row).to have_attributes(status: "updated (merged 2 into your identity.md; old copies: chi bundle trash)", merged: ["identity.md"],
                                   trash_copy: "Copied to the trash first: identity.md (/t)")
  end

  it "puts what the system bundle's run warned of on its row: installed, updated, restored" do
    mismatch = "Checksum mismatch for identity.md: expected 00000000..., got 11111111..."
    rows = %i[installed updated restored].map do |status|
      result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "1", to: "2", status: status, merged: [], behind: [], warnings: [mismatch])
      allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:sync).and_return(result)
      described_class.new(["--no-gem"], stdout: out, stderr: err).send(:system_bundle_row)
    end

    expect(rows.map(&:status)).to eq(["installed (#{mismatch})", "updated (#{mismatch})", "restored missing files (#{mismatch})"])
  end

  # A shipped bundle "paged" whose one page is +source+.
  def paged_shipped(source, version)
    root = File.join(tmp, "paged-gem", version, "lib", "samagotchi", "bundles")
    FileUtils.mkdir_p(File.join(root, "paged", "scripts"))
    File.write(File.join(root, "paged", "scripts", "board.rb"), source)
    File.write(File.join(root, "paged", "manifest.yml"),
               YAML.dump("name" => "paged", "version" => version, "scope" => "system", "files" => {}, "pages" => ["board.rb"],
                         "scripts" => { "board.rb" => "sha256:#{Digest::SHA256.hexdigest(source)}" }))
    root
  end

  it "says on a bundle's row that a page starts to read text of your sessions, and not when it did before" do
    quiet = "runtime.turns { nil }\n"
    reads = "runtime.turns(include_text: true) { nil }\n"
    old = paged_shipped(quiet, "1.0.0")
    Samagotchi::MemoryBundle::Installer.new(source: File.join(old, "paged"), name: "paged", scope: "system", strict: true, shipped_dir: old).run
    says = "page board now reads text of your sessions"
    run("--dry-run", shipped_dir: paged_shipped(reads, "1.1.0"))
    expect(line("paged")).to match(/would update \(#{says}\)\z/)
    run(shipped_dir: paged_shipped(reads, "1.1.0"))
    expect(line("paged")).to match(/updated \(#{says}\)\z/)
    run(shipped_dir: paged_shipped("#{reads}# more\n", "1.2.0"))
    expect(line("paged")).to match(/1\.2\.0\s+updated\z/)
  end

  it "puts a shipped bundle update's checksum warning on its row" do
    mismatch = "Checksum mismatch for skill.md: expected 00000000..., got 11111111..."
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "coordinator", from: "0.8.0", to: "0.9.0", status: :updated,
                                                              merged: [], behind: [], replaced: [], note: mismatch)
    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)
    expect(row.status).to eq("updated (#{mismatch})")
  end

  it "reads as merged for a file merged at the same version, with no to" do
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(
      name: "coordinator", from: "0.8.0", status: :merged, merged: ["skill.md"], behind: [], replaced: [],
      trash_copy: "Copied to the trash first: skill.md (/t)"
    )
    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)
    expect(row).to have_attributes(from: "0.8.0", to: nil, status: "merged 0.8.0 into your skill.md; old copies: chi bundle trash")

    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "0.8.0", to: "0.8.0", status: :merged, merged: ["identity.md"], behind: [], warnings: [])
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:sync).and_return(result)
    command = described_class.new(["--no-gem"], stdout: out, stderr: err)
    expect(command.send(:system_bundle_row)).to have_attributes(from: "0.8.0", to: nil, status: "merged 0.8.0 into your identity.md")
    command.instance_variable_set(:@dry_run, true)
    expect(command.send(:system_bundle_row).status).to eq("would merge 0.8.0 into your identity.md")
  end

  it "reads 'up to date' only when nothing stays behind, a warning in its note" do
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", status: :would_merge, merged: [], behind: [], replaced: [])
    command = described_class.new(["--no-gem"], stdout: out, stderr: err)
    expect(command.send(:bundle_row, update).status).to eq("up to date")

    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", status: :up_to_date, note: "index.md: not updated")
    expect(command.send(:bundle_row, update).status).to eq("up to date (index.md: not updated)")

    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", status: :up_to_date, behind: [Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "a.md", version: "1", missed: ["## Steps"])])
    expect(command.send(:bundle_row, update)).to have_attributes(status: "a.md stays behind 1: missed ## Steps (chi bundle diff x a.md)", kept: ["a.md"], to: nil)
  end

  it "shows an earlier merge in the row and clears it, this run's own merged list apart" do
    note = Samagotchi::InstalledBundles::FileStanding::MergeNote.new(file: "identity.md", version: "1", at: "2026-11-05T10:00:00Z", trash: "/long/trash")
    stamp = Samagotchi::InstalledBundles::FileStanding.local_time(note.at)
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:merge_notes).and_return([note])
    cleared = []
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:clear_merge_notes) { |notes, **| cleared << notes }
    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "1", to: "1", status: :up_to_date, merged: [], behind: [], warnings: [])
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:sync).and_return(result)
    command = described_class.new(["--no-gem"], stdout: out, stderr: err)

    expect(command.send(:system_bundle_row)).to have_attributes(status: "up to date (merged 1 into your identity.md on #{stamp}; old copies: chi bundle trash)",
                                                                merged: [], earlier: ["identity.md"], to: nil)
    expect(cleared).to eq([[note]])
    expect(Samagotchi::MemoryBundle::SystemBundle).to have_received(:clear_merge_notes).with([note], files: [])
  end

  context "with an earlier merge's note" do
    let(:note) { Samagotchi::InstalledBundles::FileStanding::MergeNote.new(file: "identity.md", version: "1", at: "2026-11-05T10:00:00Z", trash: nil) }
    let(:system) { Samagotchi::MemoryBundle::SystemBundle }

    before do
      allow(system).to receive(:merge_notes).and_return([note])
      allow(system).to receive(:clear_merge_notes)
    end

    def row_for(status, env: {}, dry_run: false, error: nil)
      allow(system).to receive(:sync).and_return(system::Result.new(from: "1", to: "1", status: status, merged: [], behind: [], warnings: [], error: error))
      command = described_class.new(["--no-gem"], stdout: out, stderr: err, env: env)
      command.instance_variable_set(:@dry_run, dry_run)
      command.send(:system_bundle_row)
    end

    it "keeps it when the row has no place for it: skipped, failed" do
      expect(row_for(:skipped, error: "off").status).not_to include("merged")
      expect(row_for(:failed, error: "boom").status).not_to include("merged")
      expect(system).to have_received(:clear_merge_notes).with([], files: []).twice
    end

    it "shows it and keeps it in a dry run" do
      expect(row_for(:up_to_date, dry_run: true).status).to include("merged 1 into your identity.md")
      expect(system).not_to have_received(:clear_merge_notes)
    end

    it "takes only the marker's own value as unattended" do
      row_for(:up_to_date, env: { Samagotchi::ChildEnv::UNATTENDED_UPDATE => "0" })
      expect(system).to have_received(:clear_merge_notes).with([note], files: [])
    end

    it "shows it and keeps it in an automatic run, which no one may read" do
      expect(row_for(:up_to_date, env: { Samagotchi::ChildEnv::UNATTENDED_UPDATE => "1" }).status).to include("merged 1 into your identity.md")
      expect(system).not_to have_received(:clear_merge_notes)
    end

    it "clears it through a row that names it, newer installed and restored too" do
      expect(row_for(:newer_installed).status).to include("merged 1 into your identity.md")
      expect(row_for(:restored).status).to include("merged 1 into your identity.md")
      expect(system).to have_received(:clear_merge_notes).with([note], files: []).twice
    end
  end

  it "gives --json's rows merged and earlier apart" do
    note = Samagotchi::InstalledBundles::FileStanding::MergeNote.new(file: "old.md", version: "1", at: nil, trash: nil)
    system = Samagotchi::MemoryBundle::SystemBundle
    allow(system).to receive(:merge_notes).and_return([note])
    allow(system).to receive(:clear_merge_notes)
    allow(system).to receive(:sync).and_return(system::Result.new(from: "1", to: "1", status: :merged, merged: ["new.md"], behind: [], warnings: []))
    json = StringIO.new
    described_class.new(%w[--no-gem --no-bundles --no-desktop --json], stdout: json, stderr: err, gem_spec: gem_spec, supported: false, state_dir: state_dir,
                                                                       web: web, bundler: true, home: Class.new { def self.current(**) = nil }).run

    row = JSON.parse(json.string).find { |candidate| candidate["component"] == "system bundle" }
    expect(row).to include("merged" => ["new.md"], "earlier" => ["old.md"])
    expect(system).to have_received(:clear_merge_notes).with([note], files: ["new.md"])
  end

  it "keeps a shipped bundle's note on a failed row, and names what that run did merge" do
    note = Samagotchi::InstalledBundles::FileStanding::MergeNote.new(file: "a.md", version: "1", at: nil, trash: nil)
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", to: "2", status: :failed, note: "boom", merged: ["b.md"], behind: [], replaced: [], earlier: [note])
    expect_any_instance_of(Samagotchi::MemoryBundle::Provenance).not_to receive(:clear_merge_notes)

    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)
    expect(row).to have_attributes(status: "failed (boom; merged 2 into your b.md)", merged: ["b.md"], earlier: [])
  end

  it "says only what merged once a real record's note is cleared" do
    source = File.join(tmp, "a.md").tap { |path| File.write(path, "A\n") }
    system = Samagotchi::MemoryBundle::SystemBundle
    mine, systems = ["x", system::BUNDLE_NAME].map do |name|
      Samagotchi::MemoryBundle::Provenance.new(name: name).tap do |provenance|
        provenance.write(files: { "a.md" => source }, scope: "system", version: "2", source_path: tmp)
      end
    end
    mine.note_merged(["a.md"], version: "2", trash: nil)
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", to: "2", status: :updated, merged: ["a.md"], behind: [], replaced: [])
    allow(system).to receive(:sync) do
      systems.note_merged(["a.md"], version: "2", trash: nil)
      system::Result.new(from: "1", to: "2", status: :updated, merged: ["a.md"], behind: [], warnings: [])
    end
    command = described_class.new(["--no-gem"], stdout: out, stderr: err)

    expect(command.send(:bundle_row, update).status).to eq("updated (merged 2 into your a.md)")
    expect(command.send(:system_bundle_row).status).to eq("updated (merged 2 into your a.md)")
    expect([mine, systems].map { |provenance| provenance.record.merge_notes }).to eq([[], []])
  end

  it "names a note on a skip row, and clears it" do
    note = Samagotchi::InstalledBundles::FileStanding::MergeNote.new(file: "a.md", version: "1", at: nil, trash: nil)
    behind = Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "b.md", version: "1")
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(name: "x", from: "1", status: :skipped, note: "not from chi", merged: [], behind: [behind], replaced: [], earlier: [note])
    expect_any_instance_of(Samagotchi::MemoryBundle::Provenance).to receive(:clear_merge_notes).with([note], files: [])

    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)
    expect(row.status).to eq("skipped (not from chi; b.md stays behind 1 (chi bundle diff x b.md); merged 1 into your a.md)")
  end

  it "reads a same-version conflict as behind in the system row and the summary, with why" do
    gone = Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "identity.md", version: "1", why: Samagotchi::InstalledBundles::FileStanding.no_merge("git not found"))
    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "1", to: "1", status: :up_to_date, merged: [], behind: [gone], warnings: [])
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:sync).and_return(result)
    command = described_class.new(["--no-gem"], stdout: out, stderr: err)

    row = command.send(:system_bundle_row)
    expect(row.status).to eq("identity.md stays behind 1: no merge possible (git not found) (chi bundle diff samagotchi-system identity.md)")
    expect(command.send(:summary, [row])).to eq("1 file stays behind (see above)")

    result.behind = [Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "identity.md", version: "1", unsure: true)]
    expect(command.send(:summary, [command.send(:system_bundle_row)])).to eq("1 file may be behind (see above)")
  end

  it "names merged files in a bundle's row, and what a dry run would merge" do
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(
      name: "known-names", from: "1", to: "2", status: :updated, merged: ["a.md"], behind: [Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "b.md", version: "2", missed: ["## Steps"])], replaced: [],
      trash_copy: "Copied to the trash first: a.md (/t)"
    )
    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)
    expect(row.status).to eq("updated (merged 2 into your a.md; b.md stays behind 2: missed ## Steps (chi bundle diff known-names b.md); old copies: chi bundle trash)")

    command = described_class.new(["--no-gem"], stdout: out, stderr: err)
    command.instance_variable_set(:@dry_run, true)
    update.trash_copy = nil
    expect(command.send(:bundle_row, update).status).to eq("would update (would merge 2 into your a.md; b.md would stay behind 2: missed ## Steps (chi bundle diff known-names b.md))")
    update.behind = []
    expect(command.send(:bundle_row, update).status).to eq("would update (would merge 2 into your a.md)")
  end

  it "names the trash copy of an edited hook it replaced" do
    update = Samagotchi::MemoryBundle::ShippedUpdate::Row.new(
      name: "known-names", from: "1", to: "2", status: :updated, behind: [], replaced: ["hooks/x.rb"],
      trash_copy: "Copied to the trash first: hooks/x.rb (/t)"
    )
    row = described_class.new(["--no-gem"], stdout: out, stderr: err).send(:bundle_row, update)

    expect(row.status).to include("replaced edited hooks/x.rb (a copy goes to the trash first)").and include("old copies: chi bundle trash")
  end

  it "leaves the bundles alone with --no-bundles or update.bundles: false" do
    install_old_plugin
    expect(run_plugin("--no-bundles")).to eq(0)
    expect(line("bundles")).to end_with("skipped (--no-bundles)")
    expect(out.string).not_to include("Also shipped")

    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("update.bundles").and_return(false)
    run_plugin
    expect(line("bundles")).to end_with("skipped (update.bundles: false)")
    expect(version_of("plugin-only")).to eq("0.0.1")
  end

  describe "a newer version of an outside bundle" do
    let(:repo) { File.join(tmp, "chi-nah") }
    let(:url) { "file://#{repo}" }
    let(:remote_tags) { Samagotchi::MemoryBundle::RemoteTags.new }

    before { Samagotchi::MemoryBundle::SystemBundle.sync }

    def git(*args) = system("git", "-C", repo, "-c", "user.name=x", "-c", "user.email=x@example.invalid", *args, exception: true)

    # chi-nah's repo with a commit and a tag per version.
    def release(*versions, tag: "v%s")
      unless File.directory?(repo)
        FileUtils.mkdir_p(repo)
        git("init", "-q")
      end
      versions.each do |version|
        text = "# Nah #{version}\n"
        File.write(File.join(repo, "nah.md"), text)
        File.write(File.join(repo, "manifest.yml"),
                   YAML.dump("name" => "chi-nah", "version" => version, "scope" => "system",
                             "files" => { "nah.md" => "sha256:#{Digest::SHA256.hexdigest(text)}" }))
        git("add", ".")
        git("commit", "-q", "-m", version)
        git("tag", format(tag, version)) if tag
      end
    end

    def bundle(*argv) = Samagotchi::BundleCommand.new(argv, stdout: StringIO.new, stderr: err).run

    def update(*argv, **) = run("--no-gem", "--no-desktop", *argv, **)

    def installed_version = Samagotchi::MemoryBundle::Provenance.new(name: "chi-nah").read[:version]

    it "names it with the command, which installs it; then the row is as before" do
      release("0.2.1")
      expect(bundle("install", url)).to eq(0)
      release("0.2.2")

      expect(update).to eq(0)
      expect(line("chi-nah")).to match(/\Achi-nah\s+0\.2\.1\s+skipped \(not from chi; 0\.2\.2 is out: chi bundle upgrade chi-nah\)\z/)
      expect(out.string).to end_with("everything is up to date; 1 outside bundle has a newer version\n")

      expect(bundle("upgrade", "chi-nah")).to eq(0)
      expect(installed_version).to eq("0.2.2")
      expect(update).to eq(0)
      expect(line("chi-nah")).to match(/\Achi-nah\s+0\.2\.2\s+skipped \(not from chi\)\z/)
      expect(out.string).to end_with("everything is up to date\n")
    end

    it "gives the address with the new tag for one installed from a tag, which the plain name would install again" do
      release("0.2.0", "0.2.2")
      expect(bundle("install", "#{url}#v0.2.0")).to eq(0)

      expect(update).to eq(0)
      expect(line("chi-nah")).to end_with("skipped (not from chi; 0.2.2 is out: chi bundle upgrade #{url}#v0.2.2)")
      expect(bundle("upgrade", "#{url}#v0.2.2")).to eq(0)
      expect(installed_version).to eq("0.2.2")
    end

    it "says it couldn't look when the host isn't reached, failing nothing" do
      release("0.2.1")
      expect(bundle("install", url)).to eq(0)
      FileUtils.remove_entry(repo)

      expect(update("--json")).to eq(0)
      row = JSON.parse(out.string).find { |r| r["component"] == "chi-nah" }
      expect(row).to include("failed" => false, "level" => nil,
                             "status" => "skipped (not from chi; couldn't look for a newer version)")
      update
      expect(out.string).to end_with("everything is up to date\n")
    end

    it "leaves the row as it was with no version tags" do
      release("0.2.1", tag: nil)
      expect(bundle("install", url)).to eq(0)
      expect(update).to eq(0)
      expect(line("chi-nah")).to end_with("skipped (not from chi)")
    end

    it "looks in a dry run too" do
      release("0.2.1")
      bundle("install", url)
      release("0.2.2")
      expect(update("--dry-run")).to eq(0)
      expect(line("chi-nah")).to include("0.2.2 is out: chi bundle upgrade chi-nah")
      expect(out.string).to end_with("(dry run: nothing was changed)\n")
    end

    context "when nothing is to be asked" do
      let(:remote_tags) { instance_double(Samagotchi::MemoryBundle::RemoteTags) }

      before do
        release("0.2.1")
        bundle("install", url)
        release("0.2.2")
      end

      it "asks no host in an automatic update" do
        expect(update(env: { Samagotchi::ChildEnv::UNATTENDED_UPDATE => "1" })).to eq(0)
        expect(line("chi-nah")).to end_with("skipped (not from chi)")
      end

      it "asks no host with --no-bundles or update.bundles: false" do
        expect(update("--no-bundles")).to eq(0)
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("update.bundles").and_return(false)
        expect(update).to eq(0)
        expect(line("bundles")).to end_with("skipped (update.bundles: false)")
      end
    end

    it "counts more than one in the last line" do
      command = described_class.new([], stdout: out, stderr: err)
      command.instance_variable_set(:@newer_outside, 2)
      row = described_class::Row.new(component: "x", status: "skipped (not from chi)")
      expect(command.send(:summary, [row])).to eq("everything is up to date; 2 outside bundles have a newer version")
    end
  end

  describe "the external bundles' re-check" do
    let(:fixture) { File.expand_path("fixtures/bundles/check/clean", __dir__) }

    # The check spec's clean bundle as +name+, with this plugin source and
    # manifest keys, installed from a folder of its own (not a shipped one).
    def install_external(name, plugin: nil, manifest: {}, dev: false, force: false)
      dir = File.join(tmp, "external", name)
      FileUtils.mkdir_p(File.dirname(dir))
      FileUtils.cp_r(fixture, dir)
      File.write(File.join(dir, "plugin.rb"), plugin) if plugin
      path = File.join(dir, "manifest.yml")
      File.write(path, Samagotchi::MemoryBundle::Shas.refresh(dir).first)
      File.write(path, YAML.dump(YAML.load_file(path).merge("name" => name).merge(manifest)))
      Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: dev, force: force).run
      dir
    end

    def stale_plugin
      <<~RUBY
        class Plugin
          def register(chi)
            chi.on(:after_tool_call) { |_event, ctx| ctx.gone_api }
          end
        end
      RUBY
    end

    def json_rows(*argv)
      status = run("--json", "--no-gem", "--no-desktop", *argv)
      [status, JSON.parse(out.string)]
    end

    def finding_rows(rows, name) = rows.select { |row| row["component"] == name && row["level"] }

    def installed_bytes
      Dir.glob(File.join(Samagotchi::InstalledBundles.dir, "**", "*")).select { |f| File.file?(f) }.to_h { |f| [f, File.binread(f)] }
    end

    it "warns about a stale name, says nothing of a clean bundle, and changes neither" do
      install_external("clean-one")
      install_external("stale-one", plugin: stale_plugin)
      Samagotchi::MemoryBundle::SystemBundle.sync
      before = installed_bytes

      status, rows = json_rows
      expect(status).to eq(0)
      expect(finding_rows(rows, "clean-one")).to be_empty
      expect(rows.find { |r| r["component"] == "clean-one" }["status"]).to eq("skipped (not from chi)")
      stale = finding_rows(rows, "stale-one")
      expect(stale.size).to eq(1)
      expect(stale.first).to include("level" => "warn", "failed" => false, "kept" => [])
      expect(stale.first["status"]).to start_with("warn api plugin.rb:3:").and include("gone_api")
      expect(installed_bytes).to eq(before)
    end

    it "names a key of the kept manifest.yml this chi doesn't know, which the record never mirrors" do
      install_external("future-one", manifest: { "card_layouts" => ["wide"] })
      record = JSON.parse(File.read(File.join(Samagotchi::InstalledBundles.dir, "future-one", "manifest.json")))
      expect(record.keys).not_to include("card_layouts")

      _, rows = json_rows
      statuses = finding_rows(rows, "future-one").map { |r| r["status"] }
      expect(statuses.size).to eq(1)
      expect(statuses.first).to match(/\Awarn unknown-key manifest\.yml:\d+: /)
        .and include(Samagotchi::BundleManifest.unknown_key_line("card_layouts"))
    end

    it "gives no missing-file row for what the kept manifest lists and the install left out, and still loads the plugin" do
      Samagotchi::MemoryPaths.system_dir.then do |dir|
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "check_note.md"), "the user's own note\n") # the install skips it: never recorded
      end
      install_external("partial", plugin: stale_plugin)
      bundle_dir = File.join(Samagotchi::InstalledBundles.dir, "partial")
      record = JSON.parse(File.read(File.join(bundle_dir, "manifest.json")))
      expect(record["files"]).to eq({})

      _, rows = json_rows
      statuses = finding_rows(rows, "partial").map { |r| r["status"] }
      expect(statuses.grep(/missing-file/)).to eq([])
      expect(statuses.size).to eq(1)
      expect(statuses.first).to start_with("warn api plugin.rb:3:").and include("gone_api")
    end

    # The kept manifest.yml rewritten by +edit+, its new sha recorded (as if installed so).
    def rewrite_kept(name)
      dir = File.join(Samagotchi::InstalledBundles.dir, name)
      kept = File.join(dir, "manifest.yml")
      File.write(kept, yield(File.read(kept)))
      record = JSON.parse(File.read(File.join(dir, "manifest.json")))
      File.write(File.join(dir, "manifest.json"), JSON.generate(record.merge("manifest_sha" => "sha256:#{Digest::SHA256.file(kept).hexdigest}")))
    end

    it "names a kept key that doesn't parse once, not again from the copy" do
      install_external("bad-kept")
      rewrite_kept("bad-kept") { |text| "#{text}needs: gh\n" }
      _, rows = json_rows
      statuses = finding_rows(rows, "bad-kept").map { |r| r["status"] }
      expect(statuses.grep(/needs: must be a list of commands/).size).to eq(1)
    end

    it "checks a bundle whose kept manifest is empty, or only comments, without dying" do
      install_external("empty-kept")
      rewrite_kept("empty-kept") { "# nothing here\n" }
      _, rows = json_rows
      expect(finding_rows(rows, "empty-kept").map { |r| r["status"] }.join).not_to include("the check died")
    end

    it "warns on an internal name only when this chi no longer has it, and says so" do
      install_external("still-there", plugin: <<~RUBY)
        class Plugin
          def register(chi) = nil
          def logged = Samagotchi::Log
        end
      RUBY
      install_external("no-longer", plugin: <<~RUBY)
        class Plugin
          def register(chi) = nil
          def thing = Samagotchi::OldInternal::Thing
        end
      RUBY

      _, rows = json_rows
      expect(finding_rows(rows, "still-there")).to be_empty
      gone = finding_rows(rows, "no-longer")
      expect(gone.size).to eq(1)
      expect(gone.first).to include("level" => "warn", "failed" => false)
      expect(gone.first["status"]).to eq("warn boundary plugin.rb: Samagotchi::OldInternal::Thing is gone from this chi, " \
                                         "so this bundle may fail (fix: use chi.* / ctx, or the names docs/plugins.md lists as stable)")
    end

    it "keeps saying a second run is up to date, the warning row repeating" do
      Samagotchi::MemoryBundle::SystemBundle.sync
      install_external("stale-one", plugin: stale_plugin)

      2.times do
        expect(run("--no-gem", "--no-desktop")).to eq(0)
        expect(line("stale-one")).to match(/\Astale-one\s+\S+\s+skipped \(not from chi\)\z/)
        expect(out.string).to include("warn api plugin.rb:3:", "Bundles not from chi are left as they are")
        expect(out.string).to end_with("everything is up to date\n")
      end
    end

    # force: installs it — an install refuses a bundle this chi is too old
    # for, and what the update re-checks is one already installed.
    it "reports a requires_chi the new chi fails as an error row, without failing the update" do
      install_external("too-old", manifest: { "requires_chi" => "< 0.1" }, force: true)
      status, rows = json_rows
      row = finding_rows(rows, "too-old").first
      expect(status).to eq(0)
      expect(row).to include("level" => "error", "failed" => false)
      expect(row["status"]).to start_with("error requires-chi manifest.yml").and include("this chi can't load it")
    end

    it "reports a plugin that no longer loads" do
      install_external("broken", plugin: "class Plugin\n  def register(chi) = chi.no_such_registration\nend\n")
      status, rows = json_rows
      expect(status).to eq(0)
      expect(finding_rows(rows, "broken").map { |r| r["status"] }).to include(a_string_including("no_such_registration"))
    end

    it "skips what only an author's source tree can act on" do
      dir = install_external("plain", plugin: "class Plugin\n  def register(chi) = nil\nend\n",
                                      manifest: { "trust_level" => "reviewed", "requires_chi" => nil, "needs" => ["no-such-command-here"] })
      FileUtils.mkdir_p(File.join(dir, "spec"))
      _, rows = json_rows
      expect(finding_rows(rows, "plain")).to be_empty
    end

    it "says an installed plugin edited since doesn't load, and leaves it" do
      install_external("edited")
      plugin = File.join(Samagotchi::MemoryBundle::Provenance.new(name: "edited").plugin_dir, "plugin.rb")
      File.write(plugin, "#{File.read(plugin)}\n# mine\n")
      _, rows = json_rows
      expect(finding_rows(rows, "edited").map { |r| r["status"] }).to include(a_string_starting_with("warn edited plugin/plugin.rb:"))
      expect(File.read(plugin)).to end_with("# mine\n")
    end

    it "says nothing of a record's class-file hooks, and leaves them" do
      install_external("old-hooks")
      LegacyHooksRecord.legacy_hooks_record("old-hooks", hooks: { "watch.rb" => "class Watch; def call(_e) = nil; end\n" })
      _, rows = json_rows
      expect(finding_rows(rows, "old-hooks")).to be_empty
      expect(File.exist?(File.join(Samagotchi::InstalledBundles.dir, "old-hooks", "hooks", "watch.rb"))).to be(true)
    end

    it "checks a dev install's linked files" do
      install_external("linked", plugin: stale_plugin, dev: true)
      _, rows = json_rows
      expect(finding_rows(rows, "linked").map { |r| r["status"] }).to contain_exactly(a_string_starting_with("warn api plugin.rb:3:"))
    end

    it "loads it with the user's config.yml settings" do
      install_external("configured", plugin: <<~RUBY)
        class Plugin
          def initialize(settings) = settings.fetch("needed")
          def register(chi) = nil
        end
      RUBY
      _, rows = json_rows
      expect(finding_rows(rows, "configured").size).to eq(1)

      File.write(Samagotchi::ConfigFile.global_path, YAML.dump("bundles" => { "configured" => { "needed" => 1 } }))
      _, rows = json_rows
      expect(finding_rows(rows, "configured")).to be_empty
    end

    it "leaves the shipped bundles out" do
      install_old_participants
      _, rows = json_rows
      expect(rows.select { |r| r["level"] }).to be_empty
    end

    it "makes a bundle whose check dies a row of its own, and goes on" do
      install_external("exits", plugin: "exit 7\n")
      install_external("exits-hard", plugin: "Process.exit!(7)\n")
      install_external("stale-one", plugin: stale_plugin)
      status, rows = json_rows
      expect(status).to eq(0)
      expect(finding_rows(rows, "exits").map { |r| r["status"] }.join).to include("SystemExit")
      expect(finding_rows(rows, "exits-hard").first).to include("level" => "error", "failed" => false)
      expect(finding_rows(rows, "exits-hard").first["status"]).to start_with("error check manifest.json: the check died")
      expect(finding_rows(rows, "stale-one").size).to eq(1)
    end

    it "names a record's manifest key that doesn't parse as an error row, in the words a source check gives it" do
      install_external("bad-cp")
      install_external("bad-needs")
      { "bad-cp" => { "context_providers" => [{ "match" => "x" }] }, "bad-needs" => { "needs" => "gh" } }.each do |name, extra|
        # A record from before chi kept the manifest: its mirror is what's read
        # (from git, which chi update doesn't clone to keep it).
        FileUtils.rm_f(File.join(Samagotchi::InstalledBundles.dir, name, "manifest.yml"))
        path = File.join(Samagotchi::InstalledBundles.dir, name, "manifest.json")
        File.write(path, JSON.generate(JSON.parse(File.read(path)).except("manifest_sha", "installed_by")
                                           .merge(extra, "source" => "https://example.invalid/#{name}")))
      end
      _, rows = json_rows
      errors = ->(name) { finding_rows(rows, name).map { |r| r["status"] }.grep(/\Aerror/) }
      expect(errors.call("bad-cp")).to eq(["error manifest manifest.yml: context_providers: an item has no name:"])
      expect(errors.call("bad-needs")).to eq(["error manifest manifest.yml: needs: must be a list of commands"])
    end

    it "takes half an answer as that bundle's own row (a child that died mid-write)" do
      install_external("half", plugin: "")
      allow(File).to receive(:read).and_wrap_original do |read, path, *rest, **opts|
        path.to_s.end_with?("answer.json") ? '[{"level' : read.call(path, *rest, **opts)
      end
      status, rows = json_rows
      expect(status).to eq(0)
      expect(finding_rows(rows, "half").first).to include("level" => "error", "failed" => false)
      expect(finding_rows(rows, "half").first["status"]).to include("the check died: JSON::ParserError")
    end

    it "gives up on a bundle whose load hangs" do
      install_external("hangs", plugin: "sleep\n")
      stub_const("Samagotchi::BundleCommand::InstalledCheck::TIMEOUT", 2)
      status, rows = json_rows
      expect(status).to eq(0)
      expect(finding_rows(rows, "hangs").first["status"]).to start_with("error check manifest.json: no answer in 2 s")
    end

    it "keeps a plugin's own printing out of --json" do
      install_external("noisy", plugin: "$stdout.puts 'hi'\nSTDOUT.puts 'hi'\nsystem('echo hi')\nclass Plugin\n  def register(chi) = nil\nend\n")
      expect(run("--json", "--no-gem", "--no-desktop")).to eq(0)
      expect { JSON.parse(out.string) }.not_to raise_error
    end

    it "leaves it out with --no-bundles or update.bundles: false" do
      install_external("stale-one", plugin: stale_plugin)
      expect(run("--no-bundles", "--no-gem", "--no-desktop")).to eq(0)
      expect(out.string).not_to include("gone_api", "external bundles")

      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("update.bundles").and_return(false)
      run("--no-gem", "--no-desktop")
      expect(out.string).not_to include("gone_api", "external bundles")
    end

    it "checks in a dry run when no newer gem is coming" do
      install_external("stale-one", plugin: stale_plugin)
      expect(run("--dry-run", "--no-desktop")).to eq(0)
      expect(out.string).to include("warn api plugin.rb:3:", "(dry run: nothing was changed)")
    end

    it "checks in the run handed over to: the new chi's" do
      install_external("stale-one", plugin: stale_plugin)
      expect(run("--no-gem", "--gem-from", "0.2.0", "--no-desktop")).to eq(0)
      expect(out.string).to include("warn api plugin.rb:3:")
    end

    describe "a record an older chi wrote, without the kept manifest" do
      def bundle_dir(name) = File.join(Samagotchi::InstalledBundles.dir, name)
      def kept(name) = File.join(bundle_dir(name), "manifest.yml")
      def record(name) = JSON.parse(File.read(File.join(bundle_dir(name), "manifest.json")))

      # As a chi before the kept manifest left it: no manifest_sha nor installed_by,
      # the kept file gone (or, keep_file, an older one there: stale), +source+ recorded.
      def make_legacy(name, source: nil, keep_file: false)
        data = record(name).except("manifest_sha", "installed_by")
        data["source"] = source if source
        File.write(File.join(bundle_dir(name), "manifest.json"), JSON.generate(data))
        keep_file ? File.write(kept(name), "name: #{name}\nversion: 0.0.1\n") : FileUtils.rm_f(kept(name))
      end

      def manifest_rows(rows, name) = rows.select { |row| row["component"] == name && row["status"].include?("manifest") }

      it "keeps it from the recorded folder, says so once, and the next run has nothing to say" do
        dir = install_external("from-dir")
        make_legacy("from-dir")
        _, rows = json_rows
        expect(manifest_rows(rows, "from-dir")).to match([a_hash_including("status" => "kept its manifest", "level" => nil, "failed" => false)])
        expect(File.read(kept("from-dir"))).to eq(File.read(File.join(dir, "manifest.yml")))
        expect(record("from-dir")["manifest_sha"]).to start_with("sha256:")

        _, rows = json_rows
        expect(manifest_rows(rows, "from-dir")).to eq([])
      end

      it "keeps it from a recorded zip, its extract removed" do
        dir = install_external("from-zip")
        zip = File.join(tmp, "from-zip.zip")
        Dir.chdir(File.dirname(dir)) { system("zip", "-qr", zip, "from-zip") || raise("zip failed") }
        make_legacy("from-zip", source: zip)
        prepared = []
        allow(Samagotchi::MemoryBundle::PreparedSource).to receive(:prepare).and_wrap_original do |m, source|
          m.call(source).tap { |p| prepared << p if source == zip }
        end

        _, rows = json_rows
        expect(manifest_rows(rows, "from-zip").map { |r| r["status"] }).to eq(["kept its manifest"])
        expect(File.read(kept("from-zip"))).to eq(File.read(File.join(dir, "manifest.yml")))
        expect(prepared.size).to eq(1)
        expect(File.exist?(prepared.first.dir)).to be(false)
      end

      it "doesn't clone a git source: the row names the command" do
        install_external("from-git")
        make_legacy("from-git", source: "https://example.invalid/chi-from-git")
        status, rows = json_rows
        expect(status).to eq(0)
        expect(manifest_rows(rows, "from-git")).to match([a_hash_including(
          "level" => "warn", "failed" => false,
          "status" => "installed by an older chi, which didn't keep its manifest: chi bundle upgrade from-git reads it again " \
                      "from https://example.invalid/chi-from-git"
        )])
        expect(File.exist?(kept("from-git"))).to be(false)
      end

      it "says a source that is gone is gone" do
        install_external("moved")
        make_legacy("moved", source: File.join(tmp, "nowhere"))
        _, rows = json_rows
        expect(manifest_rows(rows, "moved").map { |r| r["status"] }).to eq(
          ["installed by an older chi, which didn't keep its manifest: moved's recorded source #{File.join(tmp, "nowhere")} is gone: " \
           "chi bundle upgrade <path or URL of a copy>"]
        )
      end

      it "says why a source that isn't what's installed wasn't read" do
        dir = install_external("changed")
        make_legacy("changed")
        File.write(File.join(dir, "manifest.yml"), YAML.dump(YAML.load_file(File.join(dir, "manifest.yml")).merge("version" => "9.9.9")))
        _, rows = json_rows
        expect(manifest_rows(rows, "changed").map { |r| r["status"] }).to eq(
          ["installed by an older chi, which didn't keep its manifest: chi bundle upgrade changed reads it again from #{dir} " \
           "(#{dir} has changed 9.9.9, not #{record("changed")["version"]})"]
        )
      end

      it "keeps it again over a stale file, or names the command for a stale git record" do
        dir = install_external("stale-dir")
        make_legacy("stale-dir", keep_file: true)
        install_external("stale-git")
        make_legacy("stale-git", source: "https://example.invalid/stale-git", keep_file: true)
        _, rows = json_rows
        expect(manifest_rows(rows, "stale-dir").map { |r| r["status"] }).to eq(["kept its manifest"])
        expect(File.read(kept("stale-dir"))).to eq(File.read(File.join(dir, "manifest.yml")))
        expect(manifest_rows(rows, "stale-git").map { |r| r["status"] }).to eq(
          ["an older chi rewrote its record after the install, so its manifest.yml may be an earlier version's: " \
           "chi bundle upgrade stale-git reads it again from https://example.invalid/stale-git"]
        )
      end

      it "says it would keep it in a dry run, writing nothing" do
        install_external("dry-one")
        make_legacy("dry-one")
        Samagotchi::MemoryBundle::SystemBundle.sync
        before = installed_bytes
        expect(run("--dry-run", "--no-gem", "--no-desktop")).to eq(0)
        expect(out.string).to match(/^dry-one\s+would keep its manifest$/)
        expect(installed_bytes).to eq(before)
      end

      it "names an edited kept manifest" do
        install_external("edited-one")
        File.write(kept("edited-one"), "#{File.read(kept("edited-one"))}# mine\n")
        _, rows = json_rows
        expect(manifest_rows(rows, "edited-one").map { |r| r["status"] }).to eq(
          ["manifest.yml changed since it was installed, so chi reads the install record (chi bundle upgrade edited-one)"]
        )
      end

      it "keeps a shipped bundle's at the same version, the row saying so" do
        Samagotchi::MemoryBundle::Installer.new(source: File.join(plugin_shipped, "plugin-only"), name: "plugin-only", scope: "system", strict: true,
                                                shipped_dir: plugin_shipped).run
        make_legacy("plugin-only")
        run_plugin("--dry-run", "--no-gem", "--no-desktop")
        expect(line("plugin-only")).to end_with("up to date (would keep its manifest)")
        expect(File.exist?(kept("plugin-only"))).to be(false)
        run_plugin("--no-gem", "--no-desktop")
        expect(line("plugin-only")).to end_with("up to date (kept its manifest)")
        expect(File.exist?(kept("plugin-only"))).to be(true)
        run_plugin("--no-gem", "--no-desktop")
        expect(line("plugin-only")).to end_with("up to date")
      end
    end

    context "with a newer gem" do
      let(:newer) { Gem::Version.new(Samagotchi::VERSION).bump.to_s + ".0" }
      let(:fetcher) { -> { JSON.generate(version: newer) } }
      let(:no_wrapper) do
        Gem::Specification.new { |s| s.name = "samagotchi"; s.version = Samagotchi::VERSION }
                          .tap { |s| s.loaded_from = File.join(tmp, "no-wrapper", "specifications", "samagotchi.gemspec") }
      end

      it "doesn't check against this chi in a dry run: the newer one would" do
        install_external("stale-one", plugin: stale_plugin)
        expect(run("--dry-run", "--no-desktop")).to eq(0)
        expect(line("external bundles")).to end_with("not checked (chi #{newer} checks them once installed)")
        expect(out.string).not_to include("gone_api")
      end

      it "says nothing of it with no external bundle" do
        run("--dry-run", "--no-desktop")
        expect(out.string).not_to include("external bundles")
      end

      it "doesn't check against this chi when nothing can hand over to the new gem" do
        install_external("stale-one", plugin: stale_plugin)
        expect(run("--no-desktop", gem_spec: no_wrapper)).to eq(0)
        expect(execs).to be_empty
        expect(line("chi (gem)")).to include("run chi update again")
        expect(line("external bundles")).to end_with("not checked (chi #{newer} checks them: run chi update again)")
        expect(out.string).not_to include("gone_api")
      end

      it "checks against this chi when the install failed: it is what stays" do
        allow(gem_runner).to receive(:run).and_return(["no\n", false])
        install_external("stale-one", plugin: stale_plugin)
        expect(run("--no-desktop")).to eq(1)
        expect(out.string).to include("warn api plugin.rb:3:")
      end
    end
  end

  describe "the gem" do
    let(:newer) { Gem::Version.new(Samagotchi::VERSION).bump.to_s + ".0" }
    let(:fetcher) { -> { JSON.generate(version: newer) } }
    let(:wrapper_dir) { File.join(tmp, "gemhome") }
    let(:gem_spec) do
      FileUtils.mkdir_p(File.join(wrapper_dir, "bin"))
      File.write(File.join(wrapper_dir, "bin", "chi"), "")
      Gem::Specification.new { |s| s.name = "samagotchi"; s.version = Samagotchi::VERSION }
                        .tap { |s| s.loaded_from = File.join(wrapper_dir, "specifications", "samagotchi.gemspec") }
    end

    it "installs a newer one with this Ruby's gem and hands over to the wrapper, passing the flags on" do
      expect(gem_runner).to receive(:run).with(["/rb/bin/gem", "install", "samagotchi", "--no-document", "-v", newer])
                                         .and_return(["Successfully installed\n", true])
      run("--no-desktop", "--to", newer, "--json")
      expect(err.string).to include("installing samagotchi #{newer}…")
      expect(execs).to eq([[RbConfig.ruby, File.join(wrapper_dir, "bin", "chi"), "update", "--no-gem", "--gem-from",
                            Samagotchi::VERSION, "--to", newer, "--no-desktop", "--json"]])
    end

    it "shows the handed-over update as the gem row" do
      run("--no-gem", "--gem-from", "0.2.0")
      expect(line("chi (gem)")).to match(/\Achi \(gem\)\s+0\.2\.0\s+#{Regexp.escape(Samagotchi::VERSION)}\s+updated\z/)
    end

    it "accepts the target handed over by the newly installed chi" do
      expect(run("--to", Samagotchi::VERSION, "--gem-from", "0.2.0", "--json")).to eq(0)
      expect(JSON.parse(out.string).first).to include("from" => "0.2.0", "to" => Samagotchi::VERSION)
    end

    it "says would update in a dry run, installing nothing" do
      expect(gem_runner).not_to receive(:run)
      run("--dry-run")
      expect(line("chi (gem)")).to match(/#{Regexp.escape(newer)}\s+would update\z/)
      expect(execs).to be_empty
    end

    it "installs nothing when this is the newest" do
      allow(gem_update).to receive(:latest).and_return(Samagotchi::GemUpdate::Latest.new(version: Samagotchi::VERSION, source: "samagotchi"))
      expect(gem_runner).not_to receive(:run)
      run
      expect(line("chi (gem)")).to end_with("up to date")
    end

    it "says couldn't check when offline, and still syncs" do
      allow(gem_update).to receive(:latest).and_raise(Samagotchi::GemUpdate::Error, "SocketError: getaddrinfo failed")
      expect(run).to eq(0)
      expect(line("chi (gem)")).to end_with("couldn't check (SocketError: getaddrinfo failed)")
      expect(line("system bundle")).to end_with("installed")
    end

    it "reports a failed install and syncs on this version" do
      allow(gem_runner).to receive(:run).and_return([<<~TEXT, false])
        ERROR:  While executing gem ... (Errno::ENOENT)
            No such file or directory @ rb_check_realpath_internal - /g/gems/samagotchi-#{newer}
        \t/rb/lib/rubygems/installer.rb:300:in 'File.realpath'
        \t/rb/bin/gem:19:in '<main>'
      TEXT
      expect(run).to eq(1)
      expect(line("chi (gem)")).to end_with(
        "failed (ERROR:  While executing gem ... (Errno::ENOENT) " \
        "No such file or directory @ rb_check_realpath_internal - /g/gems/samagotchi-#{newer})"
      )
      expect(line("system bundle")).to end_with("installed")
      expect(execs).to be_empty
    end

    describe "one update at a time" do
      let(:holders) { [] }

      after { holders.each { |pid| end_holder(pid) } }

      def hold_lock = spawn_lock_holder(Samagotchi::UpdateLock.dir).tap { |pid| holders << pid }

      def end_holder(pid)
        Process.kill("KILL", pid)
        Process.wait(pid)
      end

      def refusal(pid) = "chi update: another chi update is running (pid #{pid}); run it again when it ends\n"

      it "refuses while another process updates: gem isn't run, no bundle is written" do
        install_old_plugin
        pid = hold_lock
        expect(gem_runner).not_to receive(:run)

        expect(run_plugin).to eq(1)
        expect(err.string).to eq(refusal(pid))
        expect(out.string).to be_empty
        expect(version_of("plugin-only")).to eq("0.0.1")
        expect(execs).to be_empty

        err.truncate(0)
        err.rewind
        expect(run_plugin("--json")).to eq(1)
        expect(err.string).to eq(refusal(pid))
        expect(out.string).to be_empty
      end

      it "leaves the pid out when it can't be read" do
        lock = double("lock", acquire: nil, holder: nil)
        expect(run(lock: lock)).to eq(1)
        expect(err.string).to eq("chi update: another chi update is running; run it again when it ends\n")
      end

      it "still dry-runs" do
        hold_lock
        expect(run("--dry-run")).to eq(0)
        expect(line("chi (gem)")).to end_with("would update")
        expect(err.string).to be_empty
      end

      it "waits in the new chi that takes over (--gem-from), and finishes after the release" do
        pid = hold_lock
        updating = Thread.new { run("--no-gem", "--gem-from", "0.2.0", "--no-desktop") }
        wait_for("the waiting line") { err.string.include?("\n") }
        expect(err.string).to eq("waiting for another chi update to finish…\n")
        expect(out.string).to be_empty

        end_holder(holders.delete(pid))
        join!(updating, "the update")
        expect(updating.value).to eq(0)
        expect(line("system bundle")).to end_with("installed")
      end

      it "lets go after a run, a failed install and an error too" do
        expect(run).to eq(0)
        expect(Samagotchi::UpdateLock).not_to be_held

        allow(gem_runner).to receive(:run).and_return(["no\n", false])
        expect(run).to eq(1)
        expect(Samagotchi::UpdateLock).not_to be_held

        allow(gem_runner).to receive(:run).and_raise("boom")
        expect { run }.to raise_error("boom")
        expect(Samagotchi::UpdateLock).not_to be_held
      end

      it "refuses a second run while the first one's gem install runs: gem ran once" do
        started = Queue.new
        finish = Queue.new
        ran = 0
        allow(gem_runner).to receive(:run) do
          ran += 1
          started << true
          pop!(finish, "the first gem install's end")
          ["Successfully installed samagotchi\n", true]
        end
        # Its own output: #run's is the second one's.
        first = Thread.new do
          described_class.new([], stdout: StringIO.new, stderr: StringIO.new, gem_spec: gem_spec, supported: false,
                                  state_dir: state_dir, web: web, gem_update: gem_update, exec: ->(argv) { execs << argv },
                                  bundler: false, home: chi_home).run
        end
        pop!(started, "the first gem install")

        expect(run).to eq(1)
        expect(err.string).to eq(refusal(Process.pid))
        finish << true
        join!(first, "the first update")
        expect(first.value).to eq(0)
        expect(ran).to eq(1)
      ensure
        finish << true
      end

      it "says why when the lock can't be taken" do
        lock = double("lock")
        allow(lock).to receive(:acquire).and_raise(Errno::EACCES, "/c/update")
        expect(gem_runner).not_to receive(:run)
        expect(run(lock: lock)).to eq(1)
        expect(err.string).to eq("chi update: couldn't take the update lock: Permission denied - /c/update\n")
        expect(out.string).to be_empty
      end
    end

    it "is skipped with --no-gem or update.gem: false" do
      expect(gem_runner).not_to receive(:run)
      run("--no-gem")
      expect(line("chi (gem)")).to end_with("skipped (--no-gem)")
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("update.gem").and_return(false)
      run
      expect(line("chi (gem)")).to end_with("skipped (update.gem: false)")
    end

    context "under Bundler" do
      let(:bundler) { true }

      it "is skipped with the bundle hint" do
        expect(gem_runner).not_to receive(:run)
        run
        expect(line("chi (gem)")).to end_with("skipped (under Bundler: bundle update samagotchi)")
      end
    end

    context "with a chi home" do
      # This process's Ruby and gem dir: it runs on the home (Record#running_here?).
      let(:home) do
        Samagotchi::ChiHome::Record.new(ruby: RbConfig.ruby, gem_home: Gem.dir, gem_path: Gem.dir, mise: nil,
                                        set_at: "t", set_by_version: "1")
      end
      let(:chi_home) { double("ChiHome", current: home, record_first!: nil) }
      let(:boot) { home.boot_argv(run: Samagotchi::ChiHome::CHI_BOOT) }

      context "from another Ruby" do
        let(:home) do
          Samagotchi::ChiHome::Record.new(ruby: "/home/bin/ruby", gem_home: "/hg", gem_path: "/hg", mise: nil,
                                          set_at: "t", set_by_version: "1")
        end
        let(:typed_here) { "#{Samagotchi::VERSION} #{Samagotchi::ThisChi.install_step}" }

        it "execs the home's chi update once, with this run's args, saying so" do
          expect(gem_runner).not_to receive(:run)
          expect(run("--to", newer, "--no-desktop")).to eq(0)
          expect(out.string).to eq("updating the chi home (/home/bin/ruby)\n")
          expect(execs).to eq([[{ described_class::IN_HOME_ENV => "1", described_class::TYPED_ENV => typed_here }, *boot, "--", "update", "--to", newer,
                                "--no-desktop"]])
        end

        context "under Bundler" do
          let(:bundler) { true }

          # The home is a chi of its own: Bundler's RUBYOPT/BUNDLE_GEMFILE
          # would load this bundle into it (worker spawns and chi web's
          # restart unbundle the same way).
          it "execs the home's chi update outside the bundle" do
            allow(Samagotchi::ChildEnv).to receive(:unbundled).and_return({ "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil })
            expect(run("--no-desktop")).to eq(0)
            expect(execs).to eq([[{ "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil, described_class::IN_HOME_ENV => "1",
                                    described_class::TYPED_ENV => typed_here },
                                  *boot, "--", "update", "--no-desktop"]])
          end
        end

        # The home's chi decides --to's floor: it may be newer than this one.
        it "hands even a --to this chi wouldn't take to the home, and the notice to stderr with --json" do
          run("--to", Samagotchi::VERSION, "--json")
          expect(err.string).to eq("updating the chi home (/home/bin/ruby)\n")
          expect(execs.first.last(4)).to eq(["update", "--to", Samagotchi::VERSION, "--json"])
        end

        it "doesn't exec again in the run it exec'd, and takes the marker out of the env" do
          env = { described_class::IN_HOME_ENV => "1", described_class::TYPED_ENV => typed_here }
          described_class.new(%w[--no-gem --no-desktop], stdout: out, stderr: err, gem_spec: gem_spec, supported: false,
                                                          state_dir: state_dir, web: web, exec: ->(argv) { execs << argv },
                                                          bundler: false, home: chi_home, env: env).run
          expect(execs).to be_empty
          expect(env).to be_empty
          expect(line("chi (gem)")).to end_with("skipped (--no-gem)")
        end
      end

      describe "the chi that was typed, not the home's" do
        def typed(value, *argv, in_home: true)
          env = { described_class::IN_HOME_ENV => ("1" if in_home), described_class::TYPED_ENV => value }.compact
          run("--no-gem", "--no-desktop", *argv, env: env).tap { expect(env).to be_empty }
        end

        def typed_line = line("chi you typed").squeeze(" ")

        it "has a row with its version and what updates it, paths with spaces too, and fails nothing" do
          expect(typed("0.0.9 /my\\ rubies/bin/gem install samagotchi")).to eq(0)
          expect(typed_line)
            .to eq("chi you typed 0.0.9 not the chi home's, so not updated: run /my\\ rubies/bin/gem install samagotchi")
          expect(out.string.lines.last).to eq("done\n")
        end

        it "is only older when it doesn't say who it is, or says it in no way this chi reads" do
          [nil, "", " ", "0.0.9", "0.0.9 ", "junk /y/bin/gem install samagotchi", "\xFF\xFE /y"].each do |value|
            expect(typed(value)).to eq(0)
            expect(typed_line).to eq("chi you typed older not updated: run chi home, then gem install samagotchi " \
                                     "with its \"running\" Ruby"), value.inspect
          end
        end

        it "has no row when it is as new as the home's or newer, or when the home's own chi was typed" do
          ["#{Samagotchi::VERSION} gem", "#{newer} gem"].each do |value|
            typed(value)
            expect(out.string).not_to include("chi you typed")
          end
          typed(nil, in_home: false)
          expect(out.string).not_to include("chi you typed")
        end

        it "is compared with the version a dry run would install" do
          env = { described_class::IN_HOME_ENV => "1", described_class::TYPED_ENV => "#{Samagotchi::VERSION} /y/gem install samagotchi" }
          run("--dry-run", "--no-desktop", "--to", newer, env: env)
          expect(typed_line)
            .to eq("chi you typed #{Samagotchi::VERSION} not the chi home's, so not updated: run /y/gem install samagotchi")
        end

        it "goes on to the chi this run installs" do
          { "0.0.9 gem" => "0.0.9 gem", nil => "" }.each do |value, passed|
            execs.clear
            run("--no-desktop", "--to", newer, env: { described_class::IN_HOME_ENV => "1", described_class::TYPED_ENV => value }.compact)
            expect(execs.first.first(2)).to eq([{ described_class::TYPED_ENV => passed }, boot.first])
          end
        end
      end

      it "installs with the home's gem into the home's gems and hands over to the home's chi" do
        installer = double("runner")
        expect(installer).to receive(:run)
          .with([home.gem_bin, "install", "samagotchi", "--no-document", "-v", newer],
                env: { "GEM_HOME" => Gem.dir, "GEM_PATH" => Gem.dir })
          .and_return(["Successfully installed\n", true])
        allow(Samagotchi::GemUpdate::Runner).to receive(:new).and_return(installer)
        described_class.new(["--no-desktop", "--to", newer], stdout: out, stderr: err, gem_spec: gem_spec, supported: false,
                                                                state_dir: state_dir, web: web, exec: ->(argv) { execs << argv },
                                                                bundler: false, home: chi_home).run
        expect(execs).to eq([boot + ["--", "update", "--no-gem", "--gem-from", Samagotchi::VERSION, "--to", newer,
                                     "--no-desktop"]])
      end
    end

    context "without a chi home yet" do
      let(:recorded) do
        Samagotchi::ChiHome::Record.new(ruby: RbConfig.ruby, gem_home: Gem.dir, gem_path: Gem.dir, mise: nil,
                                        set_at: "t", set_by_version: "1")
      end
      let(:chi_home) { double("ChiHome", current: nil) }

      it "records the first one and says so (never in a dry run)" do
        expect(chi_home).to receive(:record_first!).with(gem_spec: gem_spec, launch_path: nil, bundler: false).once
                                                   .and_return(recorded)
        run("--no-gem", "--no-desktop", "--no-bundles")
        expect(out.string.lines.first).to eq("chi home set to #{RbConfig.ruby} (chi home set to change)\n")

        run("--dry-run", "--no-gem", "--no-desktop", "--no-bundles")
      end

      # Only once this chi's own checks passed: a refused run records nothing.
      it "records nothing for a --to this chi refuses, or under Bundler" do
        expect(chi_home).not_to receive(:record_first!)
        expect(run("--to", Samagotchi::VERSION)).to eq(1)
      end

      context "under Bundler" do
        let(:bundler) { true }

        it "records nothing" do
          expect(chi_home).not_to receive(:record_first!)
          run("--no-gem", "--no-desktop", "--no-bundles")
        end
      end

      it "execs the recorded home's chi when it is on another Ruby" do
        other = recorded.with(ruby: "/helper/bin/ruby", gem_home: "/hg", gem_path: "/hg")
        allow(chi_home).to receive(:record_first!).and_return(other)
        run("--no-desktop")
        expect(out.string.lines).to eq(["chi home set to /helper/bin/ruby (chi home set to change)\n",
                                        "updating the chi home (/helper/bin/ruby)\n"])
        expect(execs.size).to eq(1)
      end
    end
  end

  describe Samagotchi::GemUpdate do
    it "parses RubyGems releases with their creation time and prerelease flag" do
      created_at = "2026-10-26T12:00:00.000Z"
      update = described_class.new(env: {}, fetcher: lambda { |url|
        expect(url.to_s).to end_with("/api/v1/versions/samagotchi.json")
        JSON.generate([{ number: "9.0.0", prerelease: false, created_at: created_at, platform: "ruby" }])
      })

      expect(update.releases).to eq([described_class::Release.new(version: "9.0.0", created_at: Time.iso8601(created_at),
                                                                  prerelease: false)])
    end

    it "wraps a malformed releases response in an Error" do
      update = described_class.new(env: {}, fetcher: ->(_url) { "<html>" })

      expect { update.releases }.to raise_error(described_class::Error, /JSON::ParserError/)
    end

    it "treats SAMAGOTCHI_UPDATE_GEM_FILE's file as the newest and installs that file" do
      spec = Gem::Specification.new do |s|
        s.name = "samagotchi"
        s.version = "9.0.0.pre2"
        s.summary = "t"
        s.authors = ["t"]
        s.files = []
      end
      gem_file = File.join(tmp, "samagotchi-9.0.0.pre2.gem")
      Gem::Package.build(spec, false, false, gem_file)
      update = described_class.new(env: { "SAMAGOTCHI_UPDATE_GEM_FILE" => gem_file }, fetcher: -> { raise "no network" }, gem_bin: "gem")
      latest = update.latest
      expect(latest.version).to eq("9.0.0.pre2")
      expect(update.install_argv(latest)).to eq(["gem", "install", gem_file, "--no-document"])

      release = update.releases.fetch(0)
      expect(release.version).to eq("9.0.0.pre2")
      expect(release.prerelease).to be(true)
      expect(release.created_at).to eq(File.mtime(gem_file))
    end

    it "runs the install with the chi home's env on top of this process's" do
      runner = double("runner")
      latest = described_class::Latest.new(version: "9.0.0", source: "samagotchi")
      expect(runner).to receive(:run).with(["/h/bin/gem", "install", "samagotchi", "--no-document", "-v", "9.0.0"],
                                           env: { "GEM_HOME" => "/hg" }).and_return(["ok", true])
      described_class.new(env: {}, runner: runner, gem_bin: "/h/bin/gem", install_env: { "GEM_HOME" => "/hg" }).install(latest)

      output, ok = described_class::Runner.new.run([RbConfig.ruby, "-e", "print ENV['CHI_X'].inspect"], env: { "CHI_X" => "1" })
      expect([output, ok]).to eq(['"1"', true])
    end

    it "reads its file from a variable that isn't a config key's env form" do
      expect(Samagotchi::Config::ENTRIES.map(&:env_key)).not_to include(described_class::LOCAL_ENV)
    end

    it "wraps a bad answer in an Error" do
      expect { described_class.new(env: {}, fetcher: -> { "<html>" }).latest }.to raise_error(described_class::Error, /JSON::ParserError/)
      expect { described_class.new(env: {}, fetcher: -> { "{}" }).latest }.to raise_error(described_class::Error, /without a version/)
    end
  end

  context "with the desktop helper (macOS)" do
    let(:supported) { true }
    let(:calls) { [] }
    let(:answer) { ["up to date\n", "", true] }
    let(:helper_child) { ->(argv) { (calls << argv) && answer } }

    def install_app(launch: { "argv" => [RbConfig.ruby] })
      plist = File.join(helper.app_path, "Contents", "Info.plist")
      FileUtils.mkdir_p([File.dirname(plist), File.dirname(helper.path)])
      File.write(plist, "<key>CFBundleShortVersionString</key>\n<string>0.0.9</string>")
      File.write(helper.path, JSON.generate(launch))
    end

    def install_desktop
      Samagotchi::MemoryBundle::Installer.new(source: File.join(shipped, "desktop"), name: "desktop", scope: "system", strict: true).run
    end

    def row(*) = [run("--no-gem", "--no-bundles", *), line("Chi Helper").sub(/\AChi Helper +/, "")]

    it "is one row, and no process, when the app isn't installed, or is skipped" do
      install_desktop
      expect(row).to eq([0, "not installed"])
      install_app
      expect(row("--no-desktop")).to eq([0, "skipped (--no-desktop)"])
      expect(calls).to eq([])
    end

    it "names the bundle to install for an app whose bundle isn't there, and fails nothing" do
      install_app
      status, text = row
      expect(status).to eq(0)
      expect(text).to match(/\A0\.0\.9 +comes with the desktop bundle now: chi bundle install desktop\z/)
      expect(calls).to eq([])
    end

    it "gets the bundle with the dev profile in the same run; a dry run says it is checked then" do
      older = File.join(tmp, "gems", "samagotchi-0.0.1", "lib", "samagotchi", "bundles")
      FileUtils.mkdir_p(File.join(older, "dev"))
      FileUtils.cp_r(File.join(shipped, "participants"), older)
      File.write(File.join(older, "dev", "manifest.yml"), YAML.dump("name" => "dev", "version" => "0.0.1", "includes" => ["participants"]))
      Samagotchi::MemoryBundle::Profile.install(File.join(older, "dev"), shipped_dir: older)
      install_app
      expect(run("--dry-run", "--no-gem")).to eq(0)
      expect(line("Chi Helper")).to end_with("checked once its bundle is installed")
      expect(calls).to eq([])
      expect(run("--no-gem")).to eq(0)
      expect(line("Chi Helper")).to end_with("  up to date")
      expect(calls.size).to eq(1)
    end

    it "runs the bundle's refresh on this chi, with the flags it needs" do
      install_desktop
      install_app
      row
      row("--dry-run", "--no-register")
      chi = Samagotchi::ThisChi.current(home: nil).argv
      expect(calls).to eq([[*chi, "bundle", "run", "desktop", "refresh"], [*chi, "bundle", "run", "desktop", "refresh", "--dry-run", "--no-register"]])
    end

    context "when the child can't run the bundle" do
      let(:answer) { ["", "chi: config.yml: unknown key x\nchi bundle run: desktop.rb changed (reinstall the bundle)\nmore\n", false] }

      it "fails the row with its reason, without its prefix or a warning before it, and still updates the bundles" do
        install_old_participants
        install_desktop
        install_app
        expect(run("--no-gem")).to eq(1)
        expect(line("Chi Helper")).to match(/\AChi Helper +0\.0\.9 +failed \(desktop\.rb changed \(reinstall the bundle\)\)\z/)
        expect(line("participants")).to end_with("updated")
        expect(out.string).to end_with("some parts failed (see above)\n")
      end
    end
  end

  # The whole table row, from an installed app's files in a temp home: the commands it runs are faked.
  context "with a real helper's files (macOS)" do
    let(:supported) { true }
    let(:commands) { [] }
    let(:swiftc) { ["", true] }
    let(:terminals) { {} }
    let(:helper_ruby) { File.join(tmp, "ruby").tap { |f| File.write(f, "") } }
    let(:runner) do
      Class.new do
        def initialize(commands, swiftc) = (@commands = commands
                                            @swiftc = swiftc)

        def run(argv)
          @commands << argv.first(2).join(" ")
          argv.include?("swiftc") && !argv.include?("--find") ? @swiftc : ["", true]
        end
      end.new(commands, swiftc)
    end
    # The bundle's own command, here in place of the child process.
    let(:macos) do
      env = { "HOME" => tmp, "PATH" => "/a" }
      launch = Samagotchi::HelperLaunch.new(env: env, sources_dir: File.join(shipped, "desktop", "scripts"))
      chi = Samagotchi::ThisChi.new(argv: [helper_ruby, helper_ruby], env: {}, source_dir: tmp)
      ChiDesktop::MacOS.new(launch: launch, chi: chi, env: env, runner: runner, register: false, arch: "arm64", terminals: terminals)
    end
    let(:helper_child) do
      lambda do |argv|
        streams = [StringIO.new, StringIO.new]
        status = ChiDesktop::Command.new(argv.drop(argv.index("desktop") + 1), platform: ->(register:) { register && macos },
                                                                               stdout: streams[0], stderr: streams[1], supported: true).run
        [*streams.map(&:string), status.zero?]
      end
    end

    before do
      require "samagotchi/bundles/desktop/scripts/command"
      Samagotchi::MemoryBundle::Installer.new(source: File.join(shipped, "desktop"), name: "desktop", scope: "system", strict: true).run
    end

    # Installed by chi 0.0.9, then edited by the block.
    def installed
      plist = File.join(macos.app_path, "Contents", "Info.plist")
      FileUtils.mkdir_p([File.dirname(plist), File.dirname(macos.launch_path)])
      File.write(plist, "<key>CFBundleShortVersionString</key>\n<string>0.0.9</string>")
      launch = macos.launch_config
      yield launch if block_given?
      File.write(macos.launch_path, JSON.generate(launch))
    end

    def row(*) = [run("--no-gem", "--no-bundles", *), line("Chi Helper").sub(/\AChi Helper +/, "")]
    def launch = JSON.parse(File.read(macos.launch_path))

    it "is not installed, or up to date with nothing run and nothing written" do
      expect(row).to eq([0, "not installed"])
      installed
      before = File.read(macos.launch_path)
      expect(row).to match([0, /\A0\.0\.9 +up to date\z/])
      expect(out.string).to end_with("everything is up to date\n")
      expect([File.read(macos.launch_path), commands]).to eq([before, []])
    end

    it "rewrites the launch file for an older version or other settings, and only says so in a dry run" do
      installed { |l| l["version"] = "0.0.9" }
      expect(row("--dry-run").last).to end_with("  up to date (would refresh the launch file)")
      expect(launch["version"]).to eq("0.0.9")
      expect(row.last).to end_with("  up to date (launch file refreshed)")
      expect(launch["version"]).to eq(Samagotchi::VERSION)
      expect(commands).to eq([])
    end

    it "rebuilds when the sources changed, keeping the Ruby, chi and PATH the file names" do
      installed do |l|
        l["sources_sha"] = "old"
        l["env"]["PATH"] = "/kept"
      end
      expect(row("--dry-run").last).to match(/\A0\.0\.9 +#{Regexp.escape(Samagotchi::VERSION)}  would update \(rebuilds and restarts it\)\z/)
      expect(commands).to eq([])
      expect(row.last).to match(/\A0\.0\.9 +#{Regexp.escape(Samagotchi::VERSION)}  updated \(restarted\)\z/)
      expect(launch).to include("sources_sha" => macos.sources_sha, "argv" => [helper_ruby, helper_ruby])
      expect(launch["env"]["PATH"]).to eq("/kept")
      expect(out.string).to end_with("done\n")
      expect(out.string).not_to include("building")
    end

    context "when the compiler fails" do
      let(:swiftc) { ["error: nope\n", false] }

      it "fails the row with the error's first line, and --json keeps the version it was for" do
        installed { |l| l["sources_sha"] = "old" }
        status, text = row
        expect([status, text]).to match([1, /\A0\.0\.9 +#{Regexp.escape(Samagotchi::VERSION)}  failed \(swiftc failed:\)\z/])
        run("--no-gem", "--no-bundles", "--json")
        expect(JSON.parse(out.string).find { |r| r["component"] == "Chi Helper" })
          .to include("from" => "0.0.9", "to" => Samagotchi::VERSION, "status" => "failed (swiftc failed:)", "failed" => true)
      end
    end

    it "fails when the Ruby the file names is gone, and leaves a newer chi's file alone" do
      installed do |l|
        l["argv"] = ["/gone/ruby", helper_ruby]
        l["sources_sha"] = "old"
      end
      status, text = row
      expect(status).to eq(1)
      expect(text).to end_with("  failed (chi not found at /gone/ruby: run chi desktop install --force from the shell whose chi it should run)")

      installed do |l|
        l["version"] = "999.0.0"
        l["sources_sha"] = "old"
      end
      before = File.read(macos.launch_path)
      status, text = row
      expect(status).to eq(0)
      expect(text).to end_with("  up to date (kept: chi 999.0.0 set it up; this chi is older)")
      expect([File.read(macos.launch_path), commands]).to eq([before, []])
    end

    context "with tmux on and no tmux found" do
      let(:terminals) { { "tmux" => { "binary" => "", "socket_dir" => "/s", "agents" => [] } } }

      it "adds the warning to the row" do
        installed
        expect(row.last).to end_with("  up to date; tmux.enabled but no tmux found on PATH: set tmux.binary")
      end
    end

    it "runs as a process of its own: the row is what the installed bundle's command printed", if: RbConfig::CONFIG["host_os"].include?("darwin") do
      installed { |l| l["sources_sha"] = "old" }
      env = { "HOME" => tmp, "XDG_CONFIG_HOME" => File.join(tmp, "config"), "XDG_STATE_HOME" => File.join(tmp, "state") }
      child = lambda do |argv|
        o, e, ok = Open3.capture3(env, *argv, stdin_data: "")
        [o, e, ok.success?]
      end
      out.truncate(0)
      out.rewind
      described_class.new(%w[--dry-run --no-gem --no-bundles --no-register], stdout: out, stderr: err, gem_spec: gem_spec, helper: helper,
                                                                             helper_child: child, supported: true, state_dir: state_dir, web: web,
                                                                             gem_update: gem_update, bundler: false, home: chi_home).run
      expect(line("Chi Helper")).to end_with("  would update (rebuilds and restarts it)")
    end
  end

  describe "live processes" do
    def listener = TCPServer.new("127.0.0.1", 0).tap { |s| servers << s }

    it "reports a worker on the previous patch in the workers row" do
      stub_const("Samagotchi::VERSION", "0.160.1")
      session_dir = File.join(state_dir, "aaaaaaaa-1")
      FileUtils.mkdir_p(session_dir)
      live_sidecar_fixture(session_dir, port: 4321, version: "0.160.0")

      run("--no-gem", "--no-bundles", "--no-desktop")

      expect(line("workers")).to include("1 live on 0.160.0: they keep it until restarted")
    end

    it "reports live workers on another version, without stopping them" do
      %w[aaaaaaaa-1 bbbbbbbb-2].each_with_index do |id, i|
        FileUtils.mkdir_p(File.join(state_dir, id))
        fields = i.zero? ? { version: "0.2.0" } : {}
        live_sidecar_fixture(File.join(state_dir, id), port: listener.addr[1], **fields)
      end
      run
      expect(line("workers")).to include("2 live on 0.2.0, an older chi: they keep it until restarted " \
                                         "(chi sessions stop aaaaaaaa bbbbbbbb); or they idle out after 30 min " \
                                         "with nothing attached")
    end

    it "says chi sessions restart for workers that can, stop for older ones, and never for idle exit 0" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.idle_exit_minutes").and_return(0)
      { "aaaaaaaa-1" => ["restart"], "bbbbbbbb-2" => [] }.each do |id, features|
        FileUtils.mkdir_p(File.join(state_dir, id))
        live_sidecar_fixture(File.join(state_dir, id), port: listener.addr[1], version: "0.2.0", features: features)
      end
      run
      expect(line("workers")).to include("2 live on 0.2.0: they keep it until restarted (chi sessions restart " \
                                         "aaaaaaaa; chi sessions stop bbbbbbbb); they never idle out")
    end

    it "probes chi web on 127.0.0.1 when web.host is lan or a LAN address" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("web.host").and_return("lan")
      command = described_class.new([], stdout: out, stderr: err, state_dir: state_dir)

      expect(command.instance_variable_get(:@web).first).to eq("127.0.0.1")
    end

    it "reports a chi web on another version" do
      server = listener
      Thread.new do
        client = server.accept
        client.readpartial(4096)
        body = JSON.generate(app: "chi-web", version: "0.2.0")
        client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        client.close
      rescue IOError
        nil
      end
      web[1] = server.addr[1]
      run
      expect(line("chi web :#{server.addr[1]}")).to include("0.2.0", "new sessions it starts run 0.2.0 too; restart it")
    end

    # A chi web started with --port: config's web.port (web) has nothing on it.
    def old_web_answering
      listener.tap do |server|
        Thread.new do
          client = server.accept
          client.readpartial(4096)
          body = JSON.generate(app: "chi-web", version: "0.2.0")
          client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          client.close
        rescue IOError
          nil
        end
      end
    end

    it "finds a chi web on the port it recorded, not config's" do
      server = old_web_answering
      Samagotchi::Web::Running.record(port: server.addr[1], path: Samagotchi::Web::Running.path(state_dir: state_dir))
      run
      expect(line("chi web :#{server.addr[1]}")).to include("0.2.0", "restart it")
    end

    it "falls back on config's port when the recorded one has gone (a chi web killed hard)" do
      server = old_web_answering
      Samagotchi::Web::Running.record(port: closed_port, path: Samagotchi::Web::Running.path(state_dir: state_dir))
      web[1] = server.addr[1]
      run
      expect(line("chi web :#{server.addr[1]}")).to include("0.2.0", "restart it")
    end

    it "says a chi web that starts newest workers only needs a restart" do
      server = listener
      Thread.new do
        client = server.accept
        client.readpartial(4096)
        body = JSON.generate(app: "chi-web", version: "0.2.0", features: %w[dir newest_workers])
        client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        client.close
      rescue IOError
        nil
      end
      web[1] = server.addr[1]
      run
      expect(line("chi web :#{server.addr[1]}")).to end_with("running old code; restart it")
    end
  end
end
