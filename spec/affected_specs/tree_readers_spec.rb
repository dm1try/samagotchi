# frozen_string_literal: true

require_relative "../../script/affected_specs/picker"
require_relative "../../script/affected_specs/tree_readers"

# A spec that reads a whole folder of the repo (or a doc) as text is tied to
# a change by no recorded run, only by a Picker RULES entry: without one a
# builder's script/affected-specs run misses it and main goes red (9 of 16
# main breaks in two weeks, 2026-12). So each spec TreeReaders finds must be
# in an `always` rule whose match covers what it reads.
RSpec.describe AffectedSpecs::TreeReaders do
  root = File.expand_path("../..", __dir__)

  # "spec path" => why no always rule covers it.
  exceptions = {
    "spec/gem_contents_spec.rb" => "lists the gem's files, reads no file's text; samagotchi.gemspec picks it"
  }.freeze

  def self.covered?(read)
    AffectedSpecs::RULES.any? do |rule|
      rule[:always] && rule[:match].any? { |glob| File.fnmatch?(glob, read.probe, File::FNM_PATHNAME) } &&
        Array(rule[:specs]).any? { |glob| File.fnmatch?(glob, read.spec, File::FNM_PATHNAME) }
    end
  end

  specs = Dir.glob(["spec/**/*_spec.rb", "lib/samagotchi/bundles/*/spec/**/*_spec.rb"], base: root)
             .reject { |path| path == "spec/affected_specs/tree_readers_spec.rb" }
  reads = described_class.new(root: root, specs: specs).reads

  it "finds the known whole-tree and doc readers" do
    found = reads.map { |read| [read.spec, read.tree] }

    expect(found).to include(["spec/log_spec.rb", "lib"], ["spec/compat_spec.rb", "spec"],
                             ["spec/require_cycle_spec.rb", "lib/samagotchi"], ["spec/docs_anchors_spec.rb", "docs"],
                             ["spec/docs_hooks_call_fields_spec.rb", "docs/hooks.md"],
                             ["spec/participants_core_files_spec.rb", "lib"],
                             ["spec/samagotchi/bundle_manifest_spec.rb", "lib/samagotchi/bundles"],
                             ["spec/samagotchi/bundle_settings_check_spec.rb", "lib/samagotchi/bundles"])
  end

  it "finds every such spec in an always rule of script/affected_specs/picker.rb" do
    missing = reads.reject { |read| exceptions.key?(read.spec) || self.class.covered?(read) }.map do |read|
      "#{read.spec} reads #{read.tree} as text: add it to an `always: true` RULES entry whose match covers " \
        "#{read.probe} (or to the exceptions here, with the reason)"
    end

    expect(missing).to eq([])
  end

  it "keeps no stale exception" do
    expect(exceptions.keys - reads.map(&:spec)).to eq([])
  end

  describe ".reads_in" do
    def trees(text, spec: "spec/web/x_spec.rb") = described_class.reads_in(spec, text).map { |read| [read.tree, read.probe] }

    it "reads a glob literal under a top folder, from the spec's folder for ../" do
      expect(trees('Dir[File.expand_path("../../lib/**/*.rb", __dir__)]')).to eq([%w[lib lib/probe.rb]])
      expect(trees('git grep -l x -- "lib/**/*.rb" ":!lib/samagotchi/bundles/participants/**"'))
        .to eq([%w[lib lib/probe.rb]])
      expect(trees('Dir.glob("spec/**/*_spec.rb", base: ROOT)')).to eq([%w[spec spec/probe_spec.rb]])
    end

    it "reads a File.join with a separate ** from a bound repo path or a top folder" do
      text = "lib = File.expand_path(\"../../lib\", __dir__)\nDir[File.join(lib, \"samagotchi\", \"**\", \"*.rb\")]"
      expect(trees(text)).to eq([["lib/samagotchi", "lib/samagotchi/probe.rb"]])
      text = "let(:root) { File.expand_path(\"../..\", __dir__) }\nDir.glob(File.join(root, \"{lib,spec}\", \"**\", \"*\"))"
      expect(trees(text)).to eq([%w[lib lib/probe.rb], %w[spec spec/probe.rb]])
    end

    it "reads a one-star glob under the shipped bundles, from a literal, a bound root or either SHIPPED_DIR" do
      manifests = [["lib/samagotchi/bundles", "lib/samagotchi/bundles/x/manifest.yml"]]
      expect(trees('Dir[File.expand_path("../../lib/samagotchi/bundles/*/manifest.yml", __dir__)]')).to eq(manifests)
      expect(trees('Dir.glob("lib/samagotchi/bundles/*/manifest.yml", base: root)')).to eq(manifests)
      expect(trees('Dir[File.expand_path("../../*/manifest.yml", __dir__)]', spec: "lib/samagotchi/bundles/btw/spec/x_spec.rb"))
        .to eq(manifests)
      expect(trees('Dir[File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "*", "manifest.yml")]')).to eq(manifests)
      expect(trees('Dir.glob(File.join(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR, "*", "hooks", "*.rb"))'))
        .to eq([["lib/samagotchi/bundles", "lib/samagotchi/bundles/x/hooks/x.rb"]])
      root = "root = File.expand_path(\"../..\", __dir__)\n"
      expect(trees("#{root}Dir[File.join(root, \"lib/samagotchi/bundles\", \"*\", \"manifest.yml\")]")).to eq(manifests)
      expect(trees("#{root}Dir[File.join(root, \"lib\", \"samagotchi\", \"bundles\", \"*\", \"manifest.yml\")]")).to eq(manifests)
    end

    it "leaves one bundle's files, another folder's one-star glob and a stubbed SHIPPED_DIR alone" do
      expect(trees(<<~RUBY)).to eq([])
        File.join(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR, "desktop", "scripts")
        File.expand_path("../../lib/samagotchi/bundles/mcp", __dir__)
        Dir.glob(File.join(bundles_dir, "*", "manifest.json"))
        Dir[File.join(tmp, "lib", "samagotchi", "bundles", "*")]
        Dir.glob(File.join(root, "spec/e2e/support/bundles/*"))
        # Dir["lib/samagotchi/bundles/*/manifest.yml"]
      RUBY
      own = "dir = File.expand_path(\"..\", __dir__)\nDir[File.join(dir, \"hooks\", \"*.rb\")]"
      expect(trees(own, spec: "lib/samagotchi/bundles/btw/spec/x_spec.rb")).to eq([])
      expect(trees(<<~RUBY)).to eq([])
        stub_const("Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR", tmp)
        Dir[File.join(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR, "*", "manifest.yml")]
      RUBY
    end

    it "reads a doc a line reads, and leaves tmp dirs, rule paths and comments alone" do
      expect(trees('File.read(File.expand_path("../../docs/hooks.md", __dir__))')).to eq([["docs/hooks.md", "docs/hooks.md"]])
      expect(trees(<<~RUBY)).to eq([])
        Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH)
        Dir.glob(File.join(@root, "src", "**", "*"))
        { "path" => "**/asked.txt" }
        # Dir["lib/**/*.rb"]
        expect(out).to include("docs/plan.md")
      RUBY
    end
  end
end
