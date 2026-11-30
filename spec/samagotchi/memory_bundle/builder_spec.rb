# frozen_string_literal: true

require "spec_helper"
require "support/legacy_hooks_record"
require "tmpdir"
require "fileutils"
require "yaml"
require "json"
require "digest"
require "open3"
require "samagotchi/memory_bundle/installer"
require "samagotchi/memory_bundle/provenance"
require "samagotchi/memory_bundle/builder"

RSpec.describe Samagotchi::MemoryBundle::Builder do
  let(:tmpdir) { Dir.mktmpdir("builder-") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:bundles_dir) { File.join(system_dir, ".bundles") }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  before do
    FileUtils.mkdir_p(system_dir)
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  def write_bundle_with_hooks(files = {}, hooks = {}, name: "test-bundle", version: "1.0.0", trust_level: "reviewed")
    src = File.join(tmpdir, "src_#{name}_#{rand(1000)}")
    FileUtils.mkdir_p(src)
    FileUtils.mkdir_p(File.join(src, "hooks"))
    files.each { |k, v| File.write(File.join(src, k), v) }
    hooks.each { |k, v| File.write(File.join(src, "hooks", k), v) }
    manifest = { "name" => name, "version" => version, "files" => {}, "hooks" => {} }
    files.each { |k, v| manifest["files"][k] = "sha256:#{Digest::SHA256.hexdigest(v)}" }
    hooks.each { |k, v| manifest["hooks"][k] = { "sha256" => "sha256:#{Digest::SHA256.hexdigest(v)}", "event" => "before_tool_call", "on_error" => "fail_closed", "priority" => 10 } }
    manifest["trust_level"] = trust_level if trust_level
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
    src
  end

  describe "memories other installed bundles own" do
    before do
      src = write_bundle_with_hooks({ "identity.md" => "# Id\n", "guide.md" => "# Guide\n" }, {}, name: "system-ish")
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "system-ish", scope: "system", strict: true).run
      File.write(File.join(system_dir, "work.md"), "# work\n")
    end

    it "are left out, each with a line saying which bundle has it" do
      out = File.join(tmpdir, "out")
      builder = described_class.new(scope: "system", out: out)
      result = builder.run

      expect(result[:files]).to eq(["work.md"])
      expect(Dir.children(out).sort).to eq(%w[manifest.yml work.md])
      expect(builder.warnings).to eq([
        "Left out guide.md: installed by bundle system-ish (name it to include it)",
        "Left out identity.md: installed by bundle system-ish (name it to include it)"
      ])
    end

    it "are included when named" do
      builder = described_class.new(scope: "system", out: File.join(tmpdir, "out"), files: %w[identity work])
      expect(builder.run[:files]).to eq(%w[identity.md work.md])
      expect(builder.warnings).to eq([])
    end

    it "are the bundle's own when it rebuilds itself" do
      builder = described_class.new(scope: "system", name: "system-ish", out: File.join(tmpdir, "out"))
      expect(builder.run[:files]).to eq(%w[guide.md identity.md work.md])
    end

    it "fail the build when nothing else is left" do
      File.delete(File.join(system_dir, "work.md"))
      builder = described_class.new(scope: "system", out: File.join(tmpdir, "out"))
      expect { builder.run }.to raise_error(described_class::BuildError,
                                            "No memories to build in system scope: every one belongs to an installed bundle " \
                                            "(guide.md, identity.md); name the ones to include")
    end
  end

  it "refuses to rebuild an installed profile, which would turn it into a plain bundle without its includes" do
    Samagotchi::MemoryBundle::Provenance.new(name: "core").write(
      files: {}, scope: "system", version: "0.1.0", source_path: "/somewhere/core", trust_level: "reviewed",
      includes: %w[loop-guard check-in]
    )
    File.write(File.join(system_dir, "work.md"), "# work\n")
    out = File.join(tmpdir, "out-profile")

    expect { described_class.new(scope: "system", name: "core", out: out).run }
      .to raise_error(described_class::BuildError,
                      "core is an installed profile (includes: loop-guard, check-in): it ships only its includes, " \
                      "so a build can't remake it; pick another --name for these memories")
    expect(File.exist?(out)).to be false
  end

  it "doesn't build an older record's class-file hooks, nor hooks/*.rb in the scope dir" do
    src = write_bundle_with_hooks({ "identity.md" => "# Id\n" }, {}, name: "build-hook", trust_level: "reviewed")
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "build-hook", scope: "system", force: false, strict: true).run
    LegacyHooksRecord.legacy_hooks_record("build-hook", hooks: { "guardrails.rb" => "class Guardrails; end\n" })
    FileUtils.mkdir_p(File.join(system_dir, "hooks"))
    File.write(File.join(system_dir, "hooks", "loose.rb"), "class Loose; end\n")
    out = File.join(tmpdir, "out")
    result = described_class.new(scope: "system", name: "build-hook", version: "1.0.0", out: out).run
    expect(Dir.exist?(File.join(out, "hooks"))).to be false
    manifest = YAML.load_file(File.join(out, "manifest.yml"))
    expect(manifest).not_to have_key("hooks")
    expect(manifest["trust_level"]).to eq("reviewed")
    expect(result[:files]).to include("identity.md")
    expect { Samagotchi::BundleManifest.read(dir: out) }.not_to raise_error
  end

  it "build without hooks still succeeds" do
    src = write_bundle_with_hooks({ "identity.md" => "# Id\n" }, {}, name: "no-hook-build")
    inst = Samagotchi::MemoryBundle::Installer.new(source: src, name: "no-hook-build", scope: "system", force: false, strict: true)
    inst.run
    out = File.join(tmpdir, "out2")
    builder = described_class.new(scope: "system", name: "no-hook-build", version: "1.0.0", out: out)
    expect { builder.run }.not_to raise_error
    manifest = YAML.load_file(File.join(out, "manifest.yml"))
    expect(manifest["hooks"]).to be_nil
  end

  it "leaves symlinked memories out and warns" do
    File.write(File.join(system_dir, "identity.md"), "# Id\n")
    secret = File.join(tmpdir, "secret.txt")
    File.write(secret, "SECRET-TOKEN-123\n")
    File.symlink(secret, File.join(system_dir, "notes.md"))
    out = File.join(tmpdir, "out-symlink")
    builder = described_class.new(scope: "system", name: "symlinked", out: out)

    result = builder.run

    expect(result[:files]).to eq(["identity.md"])
    expect(builder.warnings).to eq(["notes.md is a symlink (not included)"])
    expect(File.exist?(File.join(out, "notes.md"))).to be(false)
    expect(YAML.load_file(File.join(out, "manifest.yml"))["files"].keys).to eq(["identity.md"])
  end

  # Packing runs zip / tar in the staging dir without Dir.chdir, which moves
  # the whole process (another thread in a chdir block makes Ruby raise).
  { "packed.zip" => %w[unzip -Z1], "packed.tar.gz" => %w[tar -tzf], "packed.tar" => %w[tar -tf] }.each do |file, list|
    it "packs #{file} without changing the process's directory" do
      File.write(File.join(system_dir, "identity.md"), "# Id\n")
      out = File.join(tmpdir, file)
      entered = Queue.new
      release = Queue.new
      holder = Thread.new do
        Dir.chdir(tmpdir) do
          entered << true
          release.pop
        end
      end
      entered.pop
      begin
        described_class.new(scope: "system", name: "packed", out: out).run
      ensure
        release << true
        holder.join
      end

      entries, status = Open3.capture2(*list, out)
      expect(status).to be_success
      expect(entries.split("\n").map { |e| e.delete_prefix("./") }).to include("identity.md", "manifest.yml")
    end
  end

  it "keeps the installed bundle's needs (symbol-keyed provenance) in the built manifest" do
    fixture = File.expand_path("../../fixtures/sample_needs_bundle", __dir__)
    Samagotchi::MemoryBundle::Installer.new(source: fixture, name: "sample-needs", scope: "system", strict: true).run
    out = File.join(tmpdir, "out-needs")
    described_class.new(scope: "system", name: "sample-needs", version: "1.0.0", out: out).run
    expect(YAML.load_file(File.join(out, "manifest.yml"))["needs"]).to eq([
      { "command" => "chi-surely-missing-cmd", "why" => "stands in for gh in specs and smoke runs",
        "hint" => "put an executable chi-surely-missing-cmd on PATH" },
      { "command" => "sh" }
    ])
  end

  it "keeps the installed bundle's scripts and context providers, so the built bundle installs the same" do
    script = "puts 1\n"
    src = write_bundle_with_hooks({ "identity.md" => "# Id\n" }, {}, name: "prs")
    FileUtils.mkdir_p(File.join(src, "scripts"))
    File.write(File.join(src, "scripts", "pr.rb"), script)
    provider = { "match" => '\Ahttps://example\.com/pull/(\d+)', "name" => 'pr-\1',
                 "cmd" => "{ruby} {bundle_dir}/scripts/pr.rb {url}", "why" => "a PR", "every_seconds" => 120 }
    manifest = YAML.load_file(File.join(src, "manifest.yml"))
    manifest["scripts"] = { "pr.rb" => "sha256:#{Digest::SHA256.hexdigest(script)}" }
    manifest["context_providers"] = [provider]
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "prs", scope: "system", strict: true).run

    out = File.join(tmpdir, "out-providers")
    described_class.new(scope: "system", name: "prs", out: out).run

    built = YAML.load_file(File.join(out, "manifest.yml"))
    expect(built["scripts"]).to eq("pr.rb" => "sha256:#{Digest::SHA256.hexdigest(script)}")
    expect(built["context_providers"]).to eq([provider])
    expect(File.read(File.join(out, "scripts", "pr.rb"))).to eq(script)
    expect(Samagotchi::BundleManifest.read(dir: out).context_providers.map(&:to_h)).to eq([provider])
  end

  it "refuses a build from an installed record whose context providers don't parse, rather than dropping them" do
    src = write_bundle_with_hooks({ "identity.md" => "# Id\n" }, {}, name: "broken-prs")
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "broken-prs", scope: "system", strict: true).run
    record = File.join(Samagotchi::InstalledBundles.dir, "broken-prs", "manifest.json")
    FileUtils.rm_f(File.join(File.dirname(record), "manifest.yml")) # a record from before chi kept it: the mirror is read
    File.write(record, JSON.generate(JSON.parse(File.read(record)).merge("context_providers" => [{ "match" => "x" }])))

    expect { described_class.new(scope: "system", name: "broken-prs", out: File.join(tmpdir, "out-broken")).run }
      .to raise_error(described_class::BuildError, "the installed broken-prs's record: context_providers: an item has no name:")
  end

  it "keeps the installed bundle's file descriptions, so a rebuild's manifest has the same mappings" do
    src = write_bundle_with_hooks({ "skill_x.md" => "# Skill: x\n", "identity.md" => "# Id\n" }, {}, name: "skills-ish")
    manifest = YAML.load_file(File.join(src, "manifest.yml"))
    manifest["files"]["skill_x.md"] = { "sha256" => manifest["files"]["skill_x.md"], "description" => "Use when x" }
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "skills-ish", scope: "system", strict: true).run

    out = File.join(tmpdir, "out-descriptions")
    described_class.new(scope: "system", name: "skills-ish", out: out).run

    built = Samagotchi::BundleManifest.read(dir: out)
    expect(built.file_descriptions).to eq("skill_x.md" => "Use when x")
    expect(built.checksum_for("skill_x.md")).to eq(Digest::SHA256.hexdigest("# Skill: x\n"))
  end

  describe "from an installed bundle's kept manifest.yml" do
    def install_described(name)
      src = write_bundle_with_hooks({ "identity.md" => "# Id\n" }, {}, name: name)
      manifest = YAML.load_file(File.join(src, "manifest.yml"))
      File.write(File.join(src, "manifest.yml"), YAML.dump(manifest.merge("description" => "As installed", "card_layouts" => ["wide"],
                                                                          "context_group" => "PRs")))
      Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true).run
    end

    it "keeps its description, and carries a key this chi doesn't know, saying so" do
      install_described("described")
      out = File.join(tmpdir, "out-described")
      builder = described_class.new(scope: "system", name: "described", out: out)
      builder.run

      built = YAML.load_file(File.join(out, "manifest.yml"))
      expect(built).to include("description" => "As installed", "card_layouts" => ["wide"], "context_group" => "PRs")
      expect(builder.warnings).to include(start_with(Samagotchi::BundleManifest.unknown_key_line("card_layouts")))
    end

    it "takes --description over it" do
      install_described("described")
      out = File.join(tmpdir, "out-described-cli")
      described_class.new(scope: "system", name: "described", out: out, description: "From the CLI").run

      expect(YAML.load_file(File.join(out, "manifest.yml"))["description"]).to eq("From the CLI")
    end
  end

  it "names a project bundle after the repository, also from a linked worktree" do
    repo = File.join(File.realpath(tmpdir), "My Repo")
    FileUtils.mkdir_p(repo)
    git = %w[git -c user.name=x -c user.email=x@x -c init.defaultBranch=main]
    system(*git, "-C", repo, "init", "-q", exception: true)
    system(*git, "-C", repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
    tree = File.join(File.realpath(tmpdir), "my-repo-feature")
    system(*git, "-C", repo, "worktree", "add", "-q", "-b", "feature", tree, exception: true)

    builder = described_class.new(scope: "project", version: "1.0.0")
    names = [repo, tree].map { |dir| Dir.chdir(dir) { builder.send(:default_name, "project") } }
    expect(names).to eq(%w[chi_my-repo_memories chi_my-repo_memories])
  end

  describe "model overlays with --files" do
    before do
      { "tips.md" => "Base\n", "tips.qwen3.md" => "Qwen\n", "tips.deepseek.md" => "DeepSeek\n",
        "notes.v2.md" => "dotted\n", "other.md" => "x\n" }.each { |f, body| File.write(File.join(system_dir, f), body) }
    end

    it "a named base brings its overlays, with a note; a dotted memory without a base isn't one" do
      builder = described_class.new(scope: "system", out: File.join(tmpdir, "out"), files: %w[tips other])
      expect(builder.run[:files]).to eq(%w[tips.md tips.deepseek.md tips.qwen3.md other.md])
      expect(builder.warnings).to eq(["Included the model overlays of tips.md: tips.deepseek.md, tips.qwen3.md"])
    end

    it "warns about an overlay named without its base" do
      builder = described_class.new(scope: "system", out: File.join(tmpdir, "out"), files: %w[tips.qwen3 other])
      expect(builder.run[:files]).to eq(%w[tips.qwen3.md other.md])
      expect(builder.warnings).to eq(["tips.qwen3.md is a model overlay of tips.md, which the bundle leaves out; " \
                                      "it loads only where tips.md exists"])
    end

    it "an unfiltered build is unchanged" do
      builder = described_class.new(scope: "system", out: File.join(tmpdir, "out"))
      expect(builder.run[:files]).to eq(%w[notes.v2.md other.md tips.deepseek.md tips.md tips.qwen3.md])
      expect(builder.warnings).to eq([])
    end
  end
end
