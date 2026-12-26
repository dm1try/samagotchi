# frozen_string_literal: true

require "fileutils"
require "open3"
require "time"
require "yaml"
require_relative "../../script/bundle_readiness/report"

# script/bundle-readiness on a small git repo with a few bundles and a main
# whose commits carry the days given.
RSpec.describe BundleReadiness do
  let(:root) { git_repo }
  let(:now) { Time.parse("2026-12-24 12:00 UTC") }
  let(:exceptions) { {} }
  let(:report) { BundleReadiness::Report.new(root: root, now: now, exceptions: exceptions) }

  def git(*args, day: "2026-10-01")
    date = "#{day}T12:00:00Z"
    out, status = Open3.capture2e({ "GIT_AUTHOR_DATE" => date, "GIT_COMMITTER_DATE" => date }, "git", "-C", root,
                                  "-c", "user.name=x", "-c", "user.email=x@example.invalid", *args)
    raise out unless status.success?
  end

  def write(files)
    files.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.write(File.join(root, path), text)
    end
  end

  def commit(subject, files, day:)
    write(files)
    git("add", ".")
    git("commit", "-q", "-m", subject, day: day)
  end

  # A merge of a branch of one commit per +files+.
  def merge(subject, *commits, day:)
    git("switch", "-q", "-c", "topic")
    commits.each_with_index { |files, i| commit("part #{i}", files, day: day) }
    git("switch", "-q", "main")
    git("merge", "-q", "--no-ff", "-m", subject, "topic", day: day)
    git("branch", "-q", "-d", "topic")
  end

  def manifest(name, **more) = YAML.dump({ "name" => name, "version" => "0.1.0" }.merge(more.transform_keys(&:to_s)))
  def bundle(name, file = "manifest.yml") = "lib/samagotchi/bundles/#{name}/#{file}"

  before do
    git("symbolic-ref", "HEAD", "refs/heads/main")
    commit("Start", { bundle("nah") => manifest("nah"), bundle("tidy") => manifest("tidy"), bundle("core") => manifest("core", includes: ["tidy"]),
                      bundle("dev") => manifest("dev", includes: ["nah"]), "lib/samagotchi/engine.rb" => "x = 1\n" }, day: "2026-10-01")
  end

  describe BundleReadiness::Changes do
    subject(:changes) { described_class.new(root: root, since: "2026-11-12") }

    it "counts a merge as one change, with what it did to core and to the plugin API, and leaves releases out" do
      commit("Too old", { bundle("nah", "plugin.rb") => "0" }, day: "2026-11-11")
      merge("Merge both", { bundle("nah", "plugin.rb") => "1" }, { "lib/samagotchi/engine.rb" => "2" }, day: "2026-11-20")
      commit("Only the bundle", { bundle("nah", "plugin.rb") => "2" }, day: "2026-11-21")
      commit("An API", { bundle("nah", "plugin.rb") => "3", "lib/samagotchi/plugin/context.rb" => "3" }, day: "2026-11-22")
      commit("Release 0.9.0", { bundle("nah") => manifest("nah", version: "0.2.0"), "lib/samagotchi/version.rb" => "4" }, day: "2026-11-23")
      commit("Specs and docs aren't core code", { bundle("nah", "plugin.rb") => "4", "spec/x_spec.rb" => "", "docs/x.md" => "" }, day: "2026-11-24")
      commit("Another bundle", { bundle("tidy", "plugin.rb") => "1", "lib/samagotchi/engine.rb" => "3" }, day: "2026-11-25")

      expect(changes.of("nah").map { |change| [change.date, change.subject, change.core.any?, change.api.any?] }).to eq(
        [["2026-11-24", "Specs and docs aren't core code", false, false], ["2026-11-22", "An API", true, true],
         ["2026-11-21", "Only the bundle", false, false], ["2026-11-20", "Merge both", true, false]]
      )
    end

    it "takes the plugin API's files from script/affected-specs' list" do
      commit("Config", { bundle("nah", "plugin.rb") => "1", "lib/samagotchi/config.rb" => "1" }, day: "2026-11-20")
      expect(changes.of("nah").first.api).to eq(["lib/samagotchi/config.rb"])
    end

    it "finds each change that added requires_chi_next, not the release that dropped it nor a comment about it" do
      marked = manifest("nah", requires_chi_next: "ctx.new")
      commit("Old need", { bundle("nah") => marked }, day: "2026-11-01")
      commit("Release 0.8.0", { bundle("nah") => manifest("nah", version: "0.2.0") }, day: "2026-11-02")
      merge("Merge a need", { bundle("nah") => marked, bundle("tidy", "plugin.rb") => "1" }, day: "2026-11-20")
      commit("Still marked", { bundle("nah") => "#{marked}description: x\n" }, day: "2026-11-21")
      commit("Release 0.9.0", { bundle("nah") => "# no requires_chi_next: here\n#{manifest("nah")}" }, day: "2026-11-22")

      expect(changes.needs("nah").map(&:date)).to eq(%w[2026-11-20 2026-11-01])
      expect(changes.needs_since("nah", "2026-11-12").map(&:date)).to eq(["2026-11-20"])
      expect(changes.needs("tidy")).to eq([])
    end

    it "says so without a main branch" do
      git("branch", "-m", "other")
      expect { changes.of("nah") }.to raise_error(described_class::Error, /no main branch/)
    end
  end

  describe BundleReadiness::Names do
    subject(:names) { described_class.new(root: root) }

    it "finds a quoted name in core's code, a %w list and the page, not in a comment, another word, a bundle or the boundary list" do
      write("lib/samagotchi/a.rb" => "SOURCES = [\"nah\"]\n", "lib/samagotchi/b.rb" => "x = %w[one nah two]\n",
            "lib/samagotchi/web/public/c.js" => "const a = 'nah';\n", "bin/chi" => "#!/usr/bin/env ruby\nrun(\"nah\")\n",
            "lib/samagotchi/d.rb" => "# the \"nah\" bundle\nx = 1 # or \"nah\"\n", "lib/samagotchi/e.rb" => "x = \"nah-other\"\ny = \"say nah\"\n",
            "lib/samagotchi/web/public/f.js" => "// \"nah\"\nlet x; // 'nah'\n", "lib/samagotchi/testing/boundary.rb" => "x = \"nah\"\n",
            bundle("tidy", "plugin.rb") => "x = \"nah\"\n")
      expect(names.core_files("nah")).to eq(%w[bin/chi lib/samagotchi/a.rb lib/samagotchi/b.rb lib/samagotchi/web/public/c.js])
    end

    it "leaves out the known false hits of a name, and doesn't count a word of core's own" do
      write("lib/samagotchi/mcp_server/tools.rb" => "x = \"mcp\"\n", "lib/samagotchi/a.rb" => "x = \"mcp\"\ny = \"guardrails\"\n")
      expect(names.core_files("mcp")).to eq(["lib/samagotchi/a.rb"])
      expect(names.core_files("guardrails")).to be_nil
    end

    it "finds the specs that load a bundle, through their support files too, not through spec_helper" do
      write("spec/path_spec.rb" => "File.expand_path(\"../lib/samagotchi/bundles/nah\", __dir__)\n",
            "spec/kit_spec.rb" => "shipped_bundle(\"nah\")\n", "spec/shipped_spec.rb" => "Bundle.shipped(\"nah\", settings: {})\n",
            "spec/join_spec.rb" => "File.join(SHIPPED_DIR, \"nah\", \"plugin.rb\")\n",
            "spec/support/nah.rb" => "DIR = \"lib/samagotchi/bundles/nah\"\n", "spec/support/more.rb" => "require_relative \"nah\"\n",
            "spec/deep/support_spec.rb" => "require_relative \"../support/more\"\n",
            "spec/spec_helper.rb" => "require_relative \"support/nah\"\n", "spec/plain_spec.rb" => "require_relative \"spec_helper\"\n",
            "spec/comment_spec.rb" => "# lib/samagotchi/bundles/nah\n", "spec/other_spec.rb" => "\"lib/samagotchi/bundles/nah-other\"\n",
            "spec/gem_contents_spec.rb" => "\"lib/samagotchi/bundles/nah/manifest.yml\"\n")
      expect(names.core_specs("nah")).to eq(%w[spec/deep/support_spec.rb spec/join_spec.rb spec/kit_spec.rb spec/path_spec.rb spec/shipped_spec.rb])
    end

    it "lists only files this repo has" do
      repo = File.expand_path("../..", __dir__)
      listed = described_class::FALSE_HITS.values.flatten + described_class::DATA_SPECS + [described_class::BOUNDARY]
      expect(listed.reject { |glob| Dir.glob(glob, base: repo).any? }).to eq([])
    end
  end

  describe BundleReadiness::Report do
    it "says may leave when nothing holds a bundle, quiet when it had no change" do
      expect(report.stays("nah")).to eq([])
      expect(report.table(["nah"]).lines.last.split(/  +/))
        .to eq(["nah", "never", "0 / 0", "0", "0", "0 / 0 / 0", "may leave, once its changes are read (quiet) (in dev)"])
      commit("A change", { bundle("nah", "plugin.rb") => "1" }, day: "2026-12-01")
      expect(described_class.new(root: root, now: now, exceptions: {}).table(["nah"])).to end_with("1 / 0 / 0  may leave, once its changes are read (in dev)")
    end

    it "keeps a profile, a core member, and a bundle a chi command needs, however clean" do
      write(bundle("participants") => manifest("participants"), bundle("guardrails") => manifest("guardrails"), bundle("cost-cap") => manifest("cost-cap"))
      expect(report.names.to_h { |name| [name, report.stays(name)] }).to eq(
        "core" => ["a profile"], "cost-cap" => ["chi bundle try needs it"], "dev" => ["a profile"], "guardrails" => ["chi bundle try needs it"],
        "nah" => [], "participants" => ["chi share needs it"], "tidy" => ["in the core profile"]
      )
    end

    context "with something of every kind" do
      let(:exceptions) { { "nah" => { "Samagotchi::A" => "for A", "Samagotchi::B" => "spec: for B" } } }

      before do
        commit("Needs a new chi", { bundle("nah") => manifest("nah", requires_chi_next: true), "lib/samagotchi/plugin/api.rb" => "x = \"nah\"\n",
                                    "spec/nah_spec.rb" => "shipped_bundle(\"nah\")\n" }, day: "2026-12-10")
      end

      it "names each in the row, and lists them with NAME" do
        expect(report.stays("nah")).to eq(["needed a new chi", "exceptions", "core files name it", "core specs load it"])
        detail = report.detail("nah")
        expect(detail.lines[1]).to match(%r{\Anah +2026-12-10, 1 +1 / 1 +1 +1 +1 / 1 / 1 +stays: })
        expect(detail).to include("exceptions in its code:\n  Samagotchi::A\n", "exceptions in its specs:\n  Samagotchi::B\n",
                                  "core files that name it:\n  lib/samagotchi/plugin/api.rb\n", "core specs that load it:\n  spec/nah_spec.rb\n")
        expect(detail).to match(/^  2026-12-10 \h+ API  Needs a new chi$/)
      end

      it "forgets a need after 2 weeks, and still counts its change" do
        later = described_class.new(root: root, now: now + 86_400, exceptions: {})
        expect(later.stays("nah")).to eq(["core files name it", "core specs load it"])
        expect(later.table(["nah"]).lines.last).to match(%r{\Anah +2026-12-10, 0 .* 1 / 1 / 1 +stays: })
      end
    end
  end

  it "refuses a name that isn't a shipped bundle's" do
    out, status = Open3.capture2e(RbConfig.ruby, File.expand_path("../../script/bundle-readiness", __dir__), "no-such")
    expect([status.exitstatus, out]).to match([2, /no shipped bundle no-such\nusage: /])
  end
end
