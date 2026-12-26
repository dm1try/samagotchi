# frozen_string_literal: true

require "spec_helper"
require "support/legacy_hooks_record"
require "tmpdir"
require "json"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/memory_bundle/shipped_update"
require "samagotchi/memory_bundle/uninstaller"
require "samagotchi/plugin/loader"

RSpec.describe Samagotchi::MemoryBundle::ShippedUpdate do
  let(:tmp) { Dir.mktmpdir("shipped-update") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:shipped) { Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR }
  let(:plugin_fixture) { File.expand_path("../../fixtures/bundles/plugin-only", __dir__) }
  # A temp shipped dir with the fixture bundles answer-note and plugin-only.
  let(:noted) do
    File.join(tmp, "noted-gem", "lib", "samagotchi", "bundles").tap do |root|
      FileUtils.mkdir_p(root)
      FileUtils.cp_r([File.expand_path("../../fixtures/bundles/answer-note", __dir__), plugin_fixture], root)
    end
  end

  around { |example| with_config_home(File.join(tmp, "config")) { example.run } }

  after do
    FileUtils.remove_entry(tmp)
  end

  # A copy of a shipped bundle as an older gem shipped it: under
  # <root>/lib/samagotchi/bundles/<dir>, at +version+, each .md replaced
  # by +md+ (so the shipped one differs).
  # +from+: the shipped dir it is copied from (default chi's).
  def old_copy(dir, version: "0.0.1", md: nil, root: File.join(tmp, "gems", "samagotchi-0.0.1"), manifest: {}, from: shipped)
    dest = File.join(root, "lib", "samagotchi", "bundles", dir)
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp_r(File.join(from, dir), dest)
    data = YAML.load_file(File.join(dest, "manifest.yml"))
    data["version"] = version
    if md
      (data["files"] || {}).each_key do |key|
        File.write(File.join(dest, key), md)
        data["files"][key] = "sha256:#{Digest::SHA256.hexdigest(md)}"
      end
    end
    File.write(File.join(dest, "manifest.yml"), YAML.dump(data.merge(manifest)))
    dest
  end

  def old_plugin_copy(from: File.dirname(plugin_fixture), **options)
    old_copy("plugin-only", from: from, **options)
  end

  def install(source, name, force: false)
    # An old copy is installed as the older chi that shipped it did, from
    # its own shipped dir.
    Samagotchi::MemoryBundle::Installer.new(source: source, name: name, scope: "system", strict: true, force: force,
                                            shipped_dir: File.dirname(source)).run
  end

  # A bundle (spec/fixtures/bundles/hooked) whose older install had a
  # class-file hook, shipped with +also+ (chi's own bundles copied beside it)
  # under a temp gem dir: its upgrade retires the record's hook.
  HOOKED = File.expand_path("../../fixtures/bundles/hooked", __dir__)
  HOOK = "class Hooked\n  def call(_event) = nil\nend\n"

  # The hooked bundle at 0.0.1 from +root+, its record with hooks/hooked.rb
  # as a 0.157 install left it.
  def install_old_hooked(root, **)
    install(old_copy("hooked", from: root, **), "hooked")
    LegacyHooksRecord.legacy_hooks_record("hooked", hooks: { "hooked.rb" => { text: HOOK, meta: { "event" => "before_tool_call" } } })
    Samagotchi::MemoryBundle::Provenance.new(name: "hooked")
  end

  def ship_hooked(also: [])
    root = File.join(tmp, "hooked-gem", "lib", "samagotchi", "bundles")
    FileUtils.mkdir_p(root)
    FileUtils.cp_r(HOOKED, root) unless File.exist?(File.join(root, "hooked"))
    also.each { |dir| FileUtils.cp_r(File.join(shipped, dir), root) unless File.exist?(File.join(root, dir)) }
    root
  end

  def version_of(name) = Samagotchi::MemoryBundle::Provenance.new(name: name).read[:version]

  def shipped_version(dir)
    root = dir == "plugin-only" ? File.dirname(plugin_fixture) : shipped
    YAML.load_file(File.join(root, dir, "manifest.yml"))["version"]
  end

  def plugin_loads?(name)
    record = Samagotchi::MemoryBundle::Provenance.new(name: name).record
    installed = Samagotchi::InstalledBundles::Dir.new(name: name)
    (Samagotchi::InstalledBundles::Standing.of(name, record).refusal ||
      installed.file_refusal(:plugin, record.plugin&.file, record.plugin&.sha256)).nil?
  end

  def mtimes
    Dir.glob(File.join(system_dir, "**", "*"), File::FNM_DOTMATCH).select { |f| File.file?(f) }.to_h { |f| [f, File.mtime(f)] }
  end

  it "updates an older bundle installed from chi; the plugin loads, and a second pass changes nothing" do
    install(old_plugin_copy(from: noted), "plugin-only")

    rows = described_class.plan(shipped_dir: noted)
    expect(rows.map { |r| [r.name, r.from, r.to, r.status] }).to eq([["plugin-only", "0.0.1", shipped_version("plugin-only"), :would_update]])

    applied = described_class.apply(rows)
    expect(applied.first).to have_attributes(status: :updated, kept: [])
    expect(version_of("plugin-only")).to eq(shipped_version("plugin-only"))
    expect(Samagotchi::MemoryBundle::Provenance.new(name: "plugin-only").read[:source]).to eq(File.join(noted, "plugin-only"))
    expect(plugin_loads?("plugin-only")).to be(true)

    before = mtimes
    again = described_class.apply(described_class.plan(shipped_dir: noted))
    expect(again.map { |r| [r.name, r.status] }).to eq([["plugin-only", :up_to_date]])
    expect(mtimes).to eq(before)
  end

  it "notes the Checksum mismatch of a memory the update writes, on its row" do
    install(old_copy("answer-note", from: noted, md: "old words\n"), "answer-note")
    rows = described_class.plan(shipped_dir: noted)
    bad = rows.first.dup.tap { |row| row.source_dir = File.join(tmp, "bad", "answer-note") }
    FileUtils.mkdir_p(File.dirname(bad.source_dir))
    FileUtils.cp_r(File.join(noted, "answer-note"), bad.source_dir)
    data = YAML.load_file(File.join(bad.source_dir, "manifest.yml"))
    key = data["files"].keys.first
    data["files"][key] = "sha256:#{"0" * 64}"
    File.write(File.join(bad.source_dir, "manifest.yml"), YAML.dump(data))

    row = described_class.apply([bad]).first

    expect(row.status).to eq(:updated)
    expect(row.note).to start_with("Checksum mismatch for #{key}: expected 00000000...")
  end

  it "shows a memory checksum mismatch in a plan for a shipped bundle" do
    root = noted
    install(old_copy("answer-note", md: "old words\n", from: root), "answer-note")
    source = File.join(root, "answer-note")
    manifest_path = File.join(source, "manifest.yml")
    data = YAML.load_file(manifest_path)
    key = data["files"].keys.first
    data["files"][key] = "sha256:#{"0" * 64}"
    File.write(manifest_path, YAML.dump(data))

    row = described_class.plan(shipped_dir: root).find { |item| item.name == "answer-note" }

    expect(row).to have_attributes(status: :would_update)
    expect(row.note).to start_with("Checksum mismatch for #{key}: expected 00000000...")
  end

  it "keeps an edited .md that conflicts, and retires the record's hook" do
    root = ship_hooked
    names = install_old_hooked(root, md: "old words\n")
    File.write(File.join(system_dir, "hooked.md"), "old words\nmy note\n")

    rows = described_class.plan(shipped_dir: root)
    expect(rows.first).to have_attributes(status: :would_update, kept: ["hooked.md"])

    row = described_class.apply(rows).first
    expect(row).to have_attributes(status: :updated, kept: ["hooked.md"])
    expect(File.read(File.join(system_dir, "hooked.md"))).to eq("old words\nmy note\n")
    data = names.read
    expect(data[:version]).to eq("1.0.0")
    expect(data[:hooks].to_h).to eq({})
    expect(Dir.exist?(names.hooks_dir)).to be(false)
    expect(described_class.plan(shipped_dir: root).first.status).to eq(:up_to_date)
  end

  # answer-note as an older chi installed it: a hooks/answer_note.rb hook, no plugin.
  def install_hooked_answer_note
    source = old_copy("answer-note", from: noted)
    data = YAML.load_file(File.join(source, "manifest.yml"))
    data.delete("plugin")
    File.write(File.join(source, "manifest.yml"), YAML.dump(data))
    FileUtils.rm_f(File.join(source, "plugin.rb"))
    install(source, "answer-note")
    LegacyHooksRecord.legacy_hooks_record("answer-note", hooks: { "answer_note.rb" => {
      text: "class AnswerNote\n  def call(_event) = nil\nend\n",
      meta: { "event" => "before_tool_call", "on_error" => "log", "priority" => 50 }
    } })
    Samagotchi::MemoryBundle::Provenance.new(name: "answer-note")
  end

  def expect_on_the_plugin(names)
    record = names.read
    expect(record[:version]).to eq(YAML.load_file(File.join(noted, "answer-note", "manifest.yml"))["version"])
    expect(record[:hooks].to_h).to eq({})
    expect(File.exist?(File.join(names.hooks_dir, "answer_note.rb"))).to be(false)
    expect(File.exist?(File.join(names.bundle_dir, "bases", "answer_note.rb"))).to be(false)
    expect(plugin_loads?("answer-note")).to be(true)
  end

  it "moves a bundle that hooked through hooks/ to its plugin: the hook and its base go" do
    names = install_hooked_answer_note
    expect(File.file?(File.join(names.hooks_dir, "answer_note.rb"))).to be(true)

    row = described_class.apply(described_class.plan(shipped_dir: noted)).first
    expect(row).to have_attributes(status: :updated, replaced: [])
    expect_on_the_plugin(names)
  end

  it "moves such a bundle whose hook you edited to its plugin, the hook copied to the trash first" do
    names = install_hooked_answer_note
    File.write(File.join(names.hooks_dir, "answer_note.rb"), "# mine\n")

    rows = described_class.plan(shipped_dir: noted)
    expect(rows.first.replaced).to eq(["hooks/answer_note.rb"])
    row = described_class.apply(rows).first
    expect(row).to have_attributes(status: :updated, replaced: ["hooks/answer_note.rb"])
    expect(File.read(File.join(row.trash_copy[/\((.*)\)/, 1], "hooks", "answer_note.rb"))).to eq("# mine\n")
    expect_on_the_plugin(names)
  end

  describe "a shipped bundle an older chi installed at this version, without its manifest.yml" do
    let(:bundle_dir) { File.join(Samagotchi::InstalledBundles.dir, "plugin-only") }
    let(:kept) { File.join(bundle_dir, "manifest.yml") }

    def record = JSON.parse(File.read(File.join(bundle_dir, "manifest.json")))

    # Installed from the shipped dir, then as a chi before the kept manifest left it.
    def install_legacy(keep_file: false)
      install(File.join(noted, "plugin-only"), "plugin-only")
      File.write(File.join(bundle_dir, "manifest.json"), JSON.generate(record.except("manifest_sha", "installed_by")))
      keep_file ? File.write(kept, "name: plugin-only\nversion: 0.0.1\n") : FileUtils.rm_f(kept)
    end

    it "keeps it on apply, the plan writing nothing, and touches nothing else of the record" do
      install_legacy
      before = record
      rows = described_class.plan(shipped_dir: noted)
      expect(rows.map { |r| [r.name, r.status] }).to eq([["plugin-only", :up_to_date]])
      expect(File.exist?(kept)).to be(false)

      described_class.apply(rows)
      expect(File.read(kept)).to eq(File.read(File.join(noted, "plugin-only", "manifest.yml")))
      expect(record).to eq(before.merge("manifest_sha" => "sha256:#{Digest::SHA256.file(kept).hexdigest}"))
    end

    it "keeps it again over a stale file" do
      install_legacy(keep_file: true)
      described_class.apply(described_class.plan(shipped_dir: noted))
      expect(File.read(kept)).to eq(File.read(File.join(noted, "plugin-only", "manifest.yml")))
      expect(Samagotchi::MemoryBundle::Provenance.new(name: "plugin-only").record.manifest.origin).to eq(:kept)
    end
  end

  describe "an edit that merges clean" do
    let(:root) { File.join(tmp, "gem", "lib", "samagotchi", "bundles") }
    let(:dir) { File.join(root, "merged") }
    let(:live) { File.join(system_dir, "note.md") }

    def note(intro: "the intro", tail: "the tail")
      "# Note\n\n#{intro}\n\none\ntwo\nthree\nfour\nfive\n\n#{tail}\n"
    end

    def ship_note(version, text)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "note.md"), text)
      File.write(File.join(dir, "manifest.yml"),
                 YAML.dump({ "name" => "merged", "version" => version, "scope" => "system",
                             "files" => { "note.md" => "sha256:#{Digest::SHA256.hexdigest(text)}" } }))
    end

    before do
      ship_note("1.0.0", note)
      install(dir, "merged")
      File.write(live, note(intro: "my intro"))
      ship_note("2.0.0", note(tail: "tail two"))
    end

    it "plans it as merged, not kept, writing nothing, then merges and names the trash copy" do
      rows = described_class.plan(shipped_dir: root)
      expect(rows.first).to have_attributes(status: :would_update, merged: ["note.md"], kept: [])
      expect(File.read(live)).to eq(note(intro: "my intro"))

      row = described_class.apply(rows).first
      expect(row).to have_attributes(status: :updated, merged: ["note.md"], kept: [])
      expect(row.trash_copy).to include("Copied to the trash first: note.md")
      expect(File.read(live)).to eq(note(intro: "my intro", tail: "tail two"))
      expect(File.read(Samagotchi::MemoryBundle::Provenance.new(name: "merged").base_path("note.md"))).to eq(note(tail: "tail two"))
    end
  end

  describe "a file marked conflict at the same version" do
    let(:root) { File.join(tmp, "gem", "lib", "samagotchi", "bundles") }
    let(:dir) { File.join(root, "merged") }
    let(:live) { File.join(system_dir, "note.md") }
    let(:record) { File.join(Samagotchi::MemoryBundle::Provenance.new(name: "merged").bundle_dir, "manifest.json") }

    def note(intro: "the intro", tail: "the tail")
      "# Note\n\n#{intro}\n\none\ntwo\nthree\nfour\nfive\n\n#{tail}\n"
    end

    def ship_note(version, text, scope: "system")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "note.md"), text)
      File.write(File.join(dir, "manifest.yml"),
                 YAML.dump({ "name" => "merged", "version" => version, "scope" => scope,
                             "files" => { "note.md" => "sha256:#{Digest::SHA256.hexdigest(text)}" } }))
    end

    def mark(version:)
      raw = JSON.parse(File.read(record))
      raw["version"] = version
      raw["files"]["note.md"]["conflict"] = true
      File.write(record, JSON.pretty_generate(raw))
    end

    before do
      ship_note("1.0.0", note)
      install(dir, "merged")
      ship_note("2.0.0", note(tail: "the tail\nand a new line"))
      mark(version: "2.0.0")
    end

    it "plans would_merge, writing nothing, merges on apply, and is up to date after" do
      File.write(live, note(intro: "my intro"))

      rows = described_class.plan(shipped_dir: root)
      expect(rows.first).to have_attributes(status: :would_merge, from: "2.0.0", to: nil, merged: ["note.md"], kept: [])
      expect(File.read(live)).to eq(note(intro: "my intro"))

      row = described_class.apply(rows).first
      expect(row).to have_attributes(status: :merged, from: "2.0.0", to: nil, merged: ["note.md"])
      expect(row.trash_copy).to include("Copied to the trash first: note.md")
      expect(File.read(live)).to eq(note(intro: "my intro", tail: "the tail\nand a new line"))

      expect(described_class.plan(shipped_dir: root).first).to have_attributes(status: :up_to_date, merged: [])
    end

    it "stays quiet on a real conflict, the first run only recording its digest" do
      File.write(live, note(tail: "my tail\nand another line"))

      first = described_class.apply(described_class.plan(shipped_dir: root)).first
      expect(first).to have_attributes(status: :up_to_date, merged: [], note: nil)
      expect(File.read(live)).to eq(note(tail: "my tail\nand another line"))
      expect(JSON.parse(File.read(record))["files"]["note.md"]).to include("conflict" => true, "incoming_sha" => Digest::SHA256.hexdigest(note(tail: "the tail\nand a new line")))

      stamp = File.mtime(record)
      expect(described_class.apply(described_class.plan(shipped_dir: root)).first.status).to eq(:up_to_date)
      expect(File.mtime(record)).to eq(stamp)
    end

    it "says when the bundle has no such file now, keeping it" do
      File.write(live, note(intro: "my intro"))
      FileUtils.rm_f(File.join(dir, "note.md"))

      expect(described_class.plan(shipped_dir: root).first)
        .to have_attributes(status: :would_merge, note: nil,
                            behind: [Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "note.md", version: "2.0.0", why: "not in the bundle now, nothing to merge")])
    end

    it "leaves a project-scope bundle to chi bundle upgrade in the project" do
      project = Samagotchi::MemoryPaths.scope_dir("project")
      FileUtils.mkdir_p(project)
      File.write(File.join(project, "note.md"), note(intro: "my intro"))
      raw = JSON.parse(File.read(record))
      raw["scope"] = "project"
      File.write(record, JSON.pretty_generate(raw))

      rows = described_class.apply(described_class.plan(shipped_dir: root))
      expect(rows.first).to have_attributes(status: :up_to_date, merged: [], kept: ["note.md"])
      expect(File.read(File.join(project, "note.md"))).to eq(note(intro: "my intro"))
    end

    it "doesn't crash the plan on a marked file it can't read, and says so" do
      skip "root reads anything" if Process.uid.zero?
      File.write(live, note(intro: "my intro"))
      File.chmod(0o000, live)
      begin
        row = described_class.plan(shipped_dir: root).first
        expect(row.status).to eq(:up_to_date)
        expect(row.behind.first.line).to start_with("note.md stays behind 2.0.0: left as it is (").and include("Permission denied")
      ensure
        File.chmod(0o644, live)
      end
    end
  end

  it "fails only that row, in the plan and through apply, on an edited file it can't read at a newer version" do
    skip "root reads anything" if Process.uid.zero?
    install(old_copy("answer-note", from: noted, md: "old words\n"), "answer-note")
    install(old_plugin_copy(from: noted, md: "old words\n"), "plugin-only")
    live = File.join(system_dir, "answer_note.md")
    File.write(live, "mine\n")
    File.chmod(0o000, live)
    begin
      rows = described_class.plan(shipped_dir: noted)
      row = rows.find { |candidate| candidate.name == "answer-note" }
      expect(row.status).to eq(:failed)
      expect(row.note).to include("Permission denied", "nothing was lost")
      applied = described_class.apply(rows)
      expect(applied.find { |candidate| candidate.name == "answer-note" }.status).to eq(:failed)
      expect(applied.find { |candidate| candidate.name == "plugin-only" }.status).to eq(:updated)
    ensure
      File.chmod(0o644, live)
    end
  end

  it "says on a failed row what that run did, not what the plan expected, and notes a merge it made" do
    install(old_copy("answer-note", from: noted, md: "# T\n\nold words\n\nmore\n"), "answer-note")
    File.write(File.join(system_dir, "answer_note.md"), "# T\n\nmy words\n\nmore\n")
    rows = described_class.plan(shipped_dir: noted)
    allow_any_instance_of(Samagotchi::MemoryBundle::Provenance).to receive(:write).and_raise("the disk is full")
    allow_any_instance_of(Samagotchi::MemoryBundle::Installer).to receive(:merged_files).and_return(["answer_note.md"])
    allow_any_instance_of(Samagotchi::MemoryBundle::Installer).to receive(:trash_copy_line).and_return("the trash line")
    allow_any_instance_of(Samagotchi::MemoryBundle::Provenance).to receive(:note_merged)
    rows.first.behind = [Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "planned.md")]

    row = described_class.apply(rows).first
    expect(row).to have_attributes(status: :failed, note: "the disk is full", merged: ["answer_note.md"], kept: ["answer_note.md"], trash_copy: "the trash line")
  end

  it "keeps a skipped row's files that stay behind in the plan, and any merge note" do
    source = old_copy("answer-note", from: noted, md: "old words\n")
    install(source, "answer-note")
    File.write(File.join(system_dir, "answer_note.md"), "mine\n")
    provenance = Samagotchi::MemoryBundle::Provenance.new(name: "answer-note")
    manifest = File.join(provenance.bundle_dir, "manifest.json")
    raw = JSON.parse(File.read(manifest))
    raw["source"] = "/not/chi/answer-note"
    raw["files"]["answer_note.md"].merge!("conflict" => true, "incoming_sha" => "other", "merged_version" => "1", "merged_at" => "2026-11-05T10:00:00Z")
    File.write(manifest, JSON.generate(raw))

    row = described_class.plan(shipped_dir: noted).first
    expect(row).to have_attributes(status: :skipped, kept: ["answer_note.md"])
    expect(row.earlier.map(&:file)).to eq(["answer_note.md"])
  end

  # The plan asks about every shipped *.md, the Installer about
  # MemoryFiles.select, so the two can disagree. Pinned, not endorsed: a plan
  # that unifies them changes what these say (Merger::Upgrade#forecast).
  describe "a plan that names a file the upgrade doesn't merge" do
    let(:root) { File.join(tmp, "gem", "lib", "samagotchi", "bundles") }
    let(:dir) { File.join(root, "listed") }

    def ship_listed(version, listed)
      FileUtils.mkdir_p(dir)
      listed.each { |name, text| File.write(File.join(dir, name), text) }
      File.write(File.join(dir, "manifest.yml"),
                 YAML.dump({ "name" => "listed", "version" => version, "scope" => "system",
                             "files" => listed.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" } }))
    end

    before do
      ship_listed("1.0.0", "a.md" => "a1\n", "b.md" => "b1\n")
      Samagotchi::MemoryBundle::Installer.new(source: dir, name: "listed", scope: "system", strict: true, shipped_dir: root).run
      File.write(File.join(system_dir, "b.md"), "edited\n")
    end

    def plan_then_apply
      rows = described_class.plan(shipped_dir: root)
      [rows.first.kept, described_class.apply(rows).first.kept]
    end

    it "one dropped from files: but still shipped" do
      ship_listed("2.0.0", "a.md" => "a2\n")
      File.write(File.join(dir, "b.md"), "b2\n")

      expect(plan_then_apply).to eq([%w[b.md], []])
    end

    it "one that is now a symlink" do
      ship_listed("2.0.0", "a.md" => "a2\n")
      File.write(File.join(dir, "elsewhere"), "b2\n")
      FileUtils.rm_f(File.join(dir, "b.md"))
      File.symlink("elsewhere", File.join(dir, "b.md"))

      expect(plan_then_apply).to eq([%w[b.md], []])
    end
  end

  it "forecasts a file first copied by an interrupted version" do
    root = File.join(tmp, "gem", "lib", "samagotchi", "bundles")
    dir = File.join(root, "listed")
    ship = lambda do |version, files|
      FileUtils.mkdir_p(dir)
      files.each { |key, text| File.write(File.join(dir, key), text) }
      File.write(File.join(dir, "manifest.yml"),
                 YAML.dump({ "name" => "listed", "version" => version, "scope" => "system",
                             "files" => files.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" } }))
    end
    ship.call("1.0.0", "a.md" => "a1\n")
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: "listed", scope: "system", strict: true, shipped_dir: root).run
    ship.call("2.0.0", "a.md" => "a2\n", "b.md" => "b2\n")
    allow_any_instance_of(Samagotchi::MemoryBundle::AssetInstaller).to receive(:run).and_raise(Errno::EIO)
    expect do
      Samagotchi::MemoryBundle::Installer.new(source: dir, name: "listed", scope: "system", strict: true, upgrade: true,
                                              shipped_dir: root).run
    end.to raise_error(Samagotchi::MemoryBundle::Installer::InstallError)
    ship.call("3.0.0", "a.md" => "a3\n", "b.md" => "b3\n")
    forecasted_files = []
    allow(Samagotchi::MemoryBundle::FileState).to receive(:of).and_wrap_original do |original, key, **opts|
      forecasted_files << key
      original.call(key, **opts)
    end

    described_class.plan(shipped_dir: root)

    expect(forecasted_files).to include("b.md")
  end

  it "doesn't plan a user's own same-name memory as kept: the bundle never installed it" do
    FileUtils.mkdir_p(system_dir)
    File.write(File.join(system_dir, "answer_note.md"), "my own\n")
    install(old_copy("answer-note", from: noted, md: "old words\n"), "answer-note")

    rows = described_class.plan(shipped_dir: noted)
    expect(rows.first).to have_attributes(status: :would_update, kept: [])
    described_class.apply(rows)
    expect(File.read(File.join(system_dir, "answer_note.md"))).to eq("my own\n")
  end

  it "reports an edited hook it removes" do
    root = ship_hooked
    names = install_old_hooked(root)
    File.write(File.join(names.hooks_dir, "hooked.rb"), "# mine\n")

    row = described_class.apply(described_class.plan(shipped_dir: root)).first
    expect(row).to have_attributes(status: :updated, replaced: ["hooks/hooked.rb"])
    expect(row.trash_copy).to match(%r{\ACopied to the trash first: hooks/hooked\.rb \(.*/\.trash/hooked-\d{8}-\d{6}\)\z})
    expect(File.read(File.join(row.trash_copy[/\((.*)\)/, 1], "hooks", "hooked.rb"))).to eq("# mine\n")
    expect(Dir.exist?(names.hooks_dir)).to be(false)
  end

  # The kind/file names of a trash_copy line ("Copied to the trash first:
  # X, Y (dir)") under hooks/, guardrails/, plugin/ and scripts/.
  def asset_copies(line)
    line.to_s[/\ACopied to the trash first: (.*) \(/, 1].to_s.split(", ").grep(%r{\A(hooks|guardrails|plugin|scripts)/}).sort
  end

  it "the plan names every file the upgrade copies to the trash" do
    root = ship_hooked(also: ["github-pr"])
    names = install_old_hooked(root)
    install(old_copy("github-pr", from: root), "github-pr")
    record = JSON.parse(File.read(File.join(names.bundle_dir, "manifest.json")))
    record["hooks"]["hooked.rb"].delete("sha256")
    File.write(File.join(names.bundle_dir, "manifest.json"), JSON.generate(record))
    File.write(File.join(names.hooks_dir, "hooked.rb"), "# mine\n")
    File.write(File.join(names.hooks_dir, "extra.rb"), "# a stray file the upgrade removes too\n")
    File.write(File.join(Samagotchi::MemoryBundle::Provenance.new(name: "github-pr").scripts_dir, "pr_context.rb"), "# mine\n")

    rows = described_class.plan(shipped_dir: root)
    expect(rows.to_h { |row| [row.name, row.replaced] })
      .to eq("github-pr" => ["scripts/pr_context.rb"], "hooked" => ["hooks/extra.rb", "hooks/hooked.rb"])

    described_class.apply(rows).each do |row|
      expect(asset_copies(row.trash_copy)).to eq(rows.find { |r| r.name == row.name }.replaced.sort)
    end
  end

  it "leaves an unedited script the bundle didn't change out of the plan" do
    install(old_copy("github-pr"), "github-pr")
    expect(described_class.plan.first).to have_attributes(status: :would_update, replaced: [])
  end

  it "reports an edited plugin as replaced" do
    install(old_plugin_copy(from: noted), "plugin-only")
    File.write(Samagotchi::MemoryBundle::Provenance.new(name: "plugin-only").plugin_path, "# mine\n")
    expect(described_class.plan(shipped_dir: noted).first.replaced).to eq(["plugin/plugin.rb"])
  end

  describe "a plugin in parts (plugin: parts:)" do
    let(:parts_fixture) { File.expand_path("../../fixtures/plugin_parts_bundle", __dir__) }
    let(:parts_names) { Samagotchi::MemoryBundle::Provenance.new(name: "plugin-parts") }

    # spec/fixtures/plugin_parts_bundle shipped under a temp gem dir as plugin-parts.
    def ship_parts
      root = File.join(tmp, "parts-gem", "lib", "samagotchi", "bundles")
      FileUtils.mkdir_p(root)
      FileUtils.cp_r(parts_fixture, File.join(root, "plugin-parts")) unless File.exist?(File.join(root, "plugin-parts"))
      root
    end

    def parts_record = parts_names.record

    it "copies an edited part to the trash before the update replaces it, and lists it as edited" do
      root = ship_parts
      install(old_copy("plugin-parts", from: root), "plugin-parts")
      File.write(File.join(parts_names.plugin_dir, "shout.rb"), "# mine\n")
      expect(described_class.edited_executables("plugin-parts", parts_record)).to eq(["plugin/shout.rb"])

      rows = described_class.plan(shipped_dir: root)
      expect(rows.first).to have_attributes(status: :would_update, replaced: ["plugin/shout.rb"])

      row = described_class.apply(rows).first
      expect(row).to have_attributes(status: :updated, replaced: ["plugin/shout.rb"])
      expect(asset_copies(row.trash_copy)).to eq(["plugin/shout.rb"])
      expect(File.read(File.join(row.trash_copy[/\((.*)\)/, 1], "plugin", "shout.rb"))).to eq("# mine\n")
      expect(File.read(File.join(parts_names.plugin_dir, "shout.rb"))).to eq(File.read(File.join(parts_fixture, "shout.rb")))
    end

    it "lists edited parts before the plugin file, in the load order" do
      root = ship_parts
      install(old_copy("plugin-parts", from: root), "plugin-parts")
      %w[shout.rb plugin.rb helpers.rb].each { |file| File.write(File.join(parts_names.plugin_dir, file), "# mine\n") }
      expect(described_class.edited_executables("plugin-parts", parts_record))
        .to eq(%w[plugin/helpers.rb plugin/shout.rb plugin/plugin.rb])
    end

    it "updates a single-file install to the parts: three files in plugin/, two recorded parts" do
      root = ship_parts
      old = old_copy("plugin-parts", from: root)
      data = YAML.load_file(File.join(old, "manifest.yml"))
      data["plugin"].delete("parts")
      File.write(File.join(old, "manifest.yml"), YAML.dump(data))
      %w[helpers.rb shout.rb].each { |part| FileUtils.rm_f(File.join(old, part)) }
      install(old, "plugin-parts")
      expect(Dir.children(parts_names.plugin_dir)).to eq(["plugin.rb"])

      rows = described_class.plan(shipped_dir: root)
      expect(rows.first).to have_attributes(status: :would_update, replaced: [])
      expect(described_class.apply(rows).first).to have_attributes(status: :updated, trash_copy: nil)
      expect(Dir.children(parts_names.plugin_dir).sort).to eq(%w[helpers.rb plugin.rb shout.rb])
      expect(parts_record.plugin.parts.keys).to eq(%w[helpers.rb shout.rb])
    end
  end

  it "skips a same-named bundle that wasn't installed from chi" do
    zipped = File.join(tmp, "unpacked-plugin-only")
    FileUtils.cp_r(old_plugin_copy(from: noted), zipped)
    install(zipped, "plugin-only", force: true) # a shipped name from elsewhere takes --force
    expect(described_class.plan(shipped_dir: noted).first).to have_attributes(status: :skipped, note: "not from chi", to: nil)
  end

  it "skips a user bundle chi doesn't ship" do
    install(old_plugin_copy(from: noted, manifest: { "name" => "mine" }), "mine")
    expect(described_class.plan(shipped_dir: noted).first).to have_attributes(name: "mine", status: :skipped, note: "not from chi")
  end

  it "leaves an installed version newer than the shipped one" do
    install(old_plugin_copy(from: noted, version: "99.0.0"), "plugin-only")
    expect(described_class.plan(shipped_dir: noted).first).to have_attributes(status: :skipped, note: "newer than shipped: left")
  end

  it "skips a shipped bundle this chi can't load" do
    install(old_plugin_copy(from: noted), "plugin-only")
    newer = File.join(tmp, "new")
    root = File.join(newer, "lib", "samagotchi", "bundles")
    FileUtils.mkdir_p(root)
    FileUtils.cp_r(plugin_fixture, root)
    data = YAML.load_file(File.join(root, "plugin-only", "manifest.yml")).merge("version" => "0.9.0", "requires_chi" => ">= 99.0")
    File.write(File.join(root, "plugin-only", "manifest.yml"), YAML.dump(data))

    row = described_class.plan(shipped_dir: root).first
    expect(row).to have_attributes(status: :skipped, note: "needs chi >= 99.0", to: "0.9.0")
    expect(described_class.apply([row]).first.status).to eq(:skipped)
    expect(version_of("plugin-only")).to eq("0.0.1")
  end

  it "skips a bundle whose provenance names a scope this chi doesn't know" do
    install(old_plugin_copy(from: noted), "plugin-only")
    mjson = File.join(system_dir, ".bundles", "plugin-only", "manifest.json")
    File.write(mjson, JSON.generate(JSON.parse(File.read(mjson)).merge("scope" => "team")))

    row = described_class.plan(shipped_dir: noted).first
    expect(row).to have_attributes(status: :skipped, note: "unknown scope team: upgrade chi or reinstall", to: nil)
    expect(described_class.apply([row]).first.status).to eq(:skipped)
    expect(version_of("plugin-only")).to eq("0.0.1")
  end

  it "skips a bundle whose provenance manifest.json doesn't parse" do
    dir = File.join(system_dir, ".bundles", "broken")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "manifest.json"), "{bad")
    FileUtils.mkdir_p(File.join(system_dir, ".bundles", "list"))
    File.write(File.join(system_dir, ".bundles", "list", "manifest.json"), "[]")
    FileUtils.mkdir_p(File.join(system_dir, ".bundles", "no-manifest"))
    expect(described_class.plan.map { |r| [r.name, r.status, r.note] })
      .to eq([["broken", :skipped, "manifest.json unreadable"], ["list", :skipped, "manifest.json unreadable"]])
  end

  it "leaves the system bundle to SystemBundle and lists shipped bundles that aren't installed, grouped under their profile (one in no profile by its own name)" do
    install(old_copy("system"), "samagotchi-system")
    install(old_copy("participants"), "participants")
    expect(described_class.plan.map(&:name)).to eq(["participants"])
    expect(described_class.not_installed.map(&:name)).not_to include("participants", "samagotchi-system")
    expect(described_class.not_installed.map(&:name)).to eq(%w[check-in core dev memory-history reflect schedules vibe-peer web-search])
    expect(described_class.not_installed.find { |s| s.name == "core" }.includes).to eq(%w[loop-guard guardrails slow-commands agents-md cost-cap work-cap])
  end

  it "fails one row without stopping the rest" do
    install(old_plugin_copy(from: noted), "plugin-only")
    install(old_copy("answer-note", from: noted), "answer-note")
    rows = described_class.plan(shipped_dir: noted)
    rows.first.source_dir = File.join(tmp, "gone")

    applied = described_class.apply(rows)
    expect(applied.map(&:status)).to eq(%i[failed updated])
    expect(applied.first.note).to include("does not exist")
  end

  describe "a profile (meta bundle)" do
    let(:root) { File.join(tmp, "new", "lib", "samagotchi", "bundles") }

    # A shipped dir with copies of some real bundles, the plugin-only fixture, and a core at +version+.
    def ship_core(version, includes, members: %w[loop-guard plugin-only guardrails cost-cap])
      FileUtils.mkdir_p(root)
      members.each do |member|
        source = member == "plugin-only" ? plugin_fixture : File.join(shipped, member)
        FileUtils.cp_r(source, root) unless File.exist?(File.join(root, member))
      end
      FileUtils.mkdir_p(File.join(root, "core"))
      File.write(File.join(root, "core", "manifest.yml"),
                 YAML.dump("name" => "core", "version" => version, "scope" => "system", "includes" => includes))
      File.join(root, "core")
    end

    def core_row = described_class.plan(shipped_dir: root).find { |r| r.name == "core" }
    def installed = Samagotchi::InstalledBundles.each.map { |name, _| name }

    it "installs only a bundle new to the profile, never one the user uninstalled" do
      core = ship_core("0.1.0", %w[loop-guard plugin-only guardrails])
      Samagotchi::MemoryBundle::Profile.install(core, shipped_dir: root)
      Samagotchi::MemoryBundle::Uninstaller.new(name: "plugin-only").run
      expect(core_row).to have_attributes(status: :up_to_date, to: nil)

      ship_core("0.2.0", %w[loop-guard plugin-only guardrails cost-cap])
      expect(core_row).to have_attributes(from: "0.1.0", to: "0.2.0", status: :would_update, adds: %w[cost-cap])

      applied = described_class.apply(described_class.plan(shipped_dir: root))
      expect(applied.find { |r| r.name == "core" }).to have_attributes(status: :updated, adds: %w[cost-cap])
      expect(installed).to eq(%w[core cost-cap guardrails loop-guard])
      expect(version_of("core")).to eq("0.2.0")
      expect(core_row.status).to eq(:up_to_date)
    end

    it "keeps a recorded member when core drops it, updates it, and removes it with core" do
      core = ship_core("0.1.0", %w[loop-guard plugin-only guardrails], members: %w[loop-guard plugin-only guardrails])
      Samagotchi::MemoryBundle::Profile.install(core, shipped_dir: root)

      manifest_path = File.join(root, "plugin-only", "manifest.yml")
      manifest = YAML.load_file(manifest_path).merge("version" => "2.0.0")
      File.write(manifest_path, YAML.dump(manifest))
      ship_core("0.2.0", %w[loop-guard guardrails], members: %w[loop-guard plugin-only guardrails])

      rows = described_class.plan(shipped_dir: root)
      expect(rows.find { |row| row.name == "core" }).to have_attributes(status: :would_update, adds: [])
      expect(rows.find { |row| row.name == "plugin-only" }).to have_attributes(status: :would_update)

      applied = described_class.apply(rows)
      expect(applied.find { |row| row.name == "core" }).to have_attributes(status: :updated)
      expect(applied.find { |row| row.name == "plugin-only" }).to have_attributes(status: :updated)
      expect(version_of("plugin-only")).to eq("2.0.0")
      expect(installed).to include("plugin-only")
      expect(Samagotchi::MemoryBundle::Provenance.new(name: "core").read[:includes]).to include("plugin-only")

      result = Samagotchi::MemoryBundle::Profile.uninstall("core", shipped_dir: root)
      expect(result.removed).to include("plugin-only")
      expect(installed).not_to include("plugin-only", "core")
    end

    # chi update's path (UpdateCommand#bundle_row adds the lines to the row's note).
    it "names a new member's memory file the user already had, left as theirs" do
      core = ship_core("0.1.0", %w[loop-guard], members: %w[loop-guard guardrails])
      Samagotchi::MemoryBundle::Profile.install(core, shipped_dir: root)
      File.write(File.join(system_dir, "guardrails.md"), "mine\n")
      ship_core("0.2.0", %w[loop-guard guardrails], members: %w[loop-guard guardrails])

      row = described_class.apply([core_row]).first
      expect(row).to have_attributes(status: :updated, adds: %w[guardrails],
                                     kept_own: [Samagotchi::MemoryBundle::Profile.kept_own_line("guardrails", "guardrails.md")])
      expect(File.read(File.join(system_dir, "guardrails.md"))).to eq("mine\n")
    end

    it "retries a member that isn't recorded at the same version" do
      core = ship_core("0.1.0", %w[loop-guard guardrails])
      Samagotchi::MemoryBundle::Provenance.new(name: "core")
        .write(files: {}, scope: "system", version: "0.1.0", source_path: core, includes: %w[loop-guard])

      expect(core_row).to have_attributes(from: "0.1.0", to: nil, status: :would_update, adds: %w[guardrails])
      expect(described_class.apply([core_row]).first).to have_attributes(status: :updated, adds: %w[guardrails])
      expect(Samagotchi::MemoryBundle::Provenance.new(name: "core").read[:includes]).to eq(%w[loop-guard guardrails])
    end

    it "plans a member chi doesn't ship as one to install, and apply fails the row" do
      core = ship_core("0.1.0", %w[loop-guard])
      Samagotchi::MemoryBundle::Profile.install(core, shipped_dir: root)
      ship_core("0.1.0", %w[loop-guard gone])

      expect(core_row).to have_attributes(status: :would_update, adds: %w[gone])
      expect(described_class.apply([core_row]).first).to have_attributes(status: :failed, adds: [])
    end

    it "doesn't count a member this chi can't load, and fails the row when a member fails" do
      core = ship_core("0.1.0", %w[loop-guard cost-cap])
      Samagotchi::MemoryBundle::Provenance.new(name: "core")
        .write(files: {}, scope: "system", version: "0.1.0", source_path: core, includes: [])
      cost_cap = File.join(root, "cost-cap", "manifest.yml")
      File.write(cost_cap, YAML.dump(YAML.load_file(cost_cap).merge("requires_chi" => ">= 99.0")))
      expect(described_class.plan(shipped_dir: root, chi_version: "1.0.0").first).to have_attributes(adds: %w[loop-guard])

      File.write(cost_cap, YAML.dump(YAML.load_file(cost_cap).merge("requires_chi" => nil, "plugin" => { "file" => "gone.rb" })))
      row = described_class.apply([core_row]).first
      expect(row).to have_attributes(status: :failed, adds: %w[loop-guard])
      expect(row.note).to include("cost-cap", "gone.rb")
      expect(installed).to eq(%w[core loop-guard])
    end
  end
end
