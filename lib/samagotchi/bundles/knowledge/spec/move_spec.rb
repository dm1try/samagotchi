# frozen_string_literal: true

require "fileutils"
require "json"
require "samagotchi/testing/rspec"

# Project catalogs follow a marked folder's move without deleting its index.
RSpec.describe "The knowledge bundle after a project moves", :bundle do
  before do
    skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1"
    mark(old)
    FileUtils.mkdir_p(File.join(old, "docs"))
    File.write(File.join(old, "docs", "sso.md"), "# SSO\n\ncookie zebra\n")
  end

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:root) { File.realpath(sandbox.root) }
  let(:old) { File.join(root, "old-notes") }
  let(:new) { File.join(root, "new-notes") }
  let(:project_id) { "notes-1a2b3c4d" }
  let(:bundle) { load_bundle(bundle_dir, settings: { "refresh_budget_ms" => 10_000 }, host: { cwd: old, session_id: "s-1" }) }

  def mark(dir)
    FileUtils.mkdir_p(File.join(dir, ".chi"))
    File.write(File.join(dir, ".chi", "project.yml"), "id: #{project_id}\n")
  end

  def claim_root(dir)
    memories = bundle.ctx.project.memories_dir
    FileUtils.mkdir_p(memories)
    File.write(File.join(memories, ".root"), "#{dir}\n")
  end

  def add_folder(location, name)
    bundle.tool("knowledge_add", kind: "folder", location: location, max_age: "never", name: name)
  end

  def move_folder
    FileUtils.mv(old, new)
    bundle.set(cwd: new)
  end

  def catalog = bundle.plugin.catalog_for(bundle.ctx, nil)
  def store = bundle.plugin.store_for(catalog)
  def search(query) = bundle.tool("knowledge_search", query: query)
  def log_lines = File.readlines(File.join(catalog.dir, "queries.jsonl")).map { |line| JSON.parse(line) }

  def make_missing
    add_folder(File.join(old, "docs"), "docs-folder")
    catalog.update do |data|
      source = data["sources"].find { |entry| entry["name"] == "docs-folder" }
      source.merge!("last_error" => "missing folder", "refreshed_at" => nil)
    end
    FileUtils.rm_rf(File.join(old, "docs"))
  end

  def warnings = bundle.notices.select { |notice| notice.text.start_with?("knowledge:") }

  it "follows a moved folder source on search and rewrites hit paths and pointers" do
    add_folder(File.join(old, "docs"), "docs-folder")
    move_folder

    out = search("zebra")

    expect(catalog.load["root"]).to eq(new)
    expect(catalog.source("docs-folder")["location"]).to eq(File.join(new, "docs"))
    expect(out).to include("#{new}/docs/sso.md:1")
    expect(bundle.found).to include({ kind: "file", path: "#{new}/docs/sso.md" })
    expect(log_lines.last["top"]).to include("#{new}/docs/sso.md")
  end

  it "updates metadata on list without deleting or reindexing rows" do
    add_folder(File.join(old, "docs"), "docs-folder")
    listed_at = catalog.source("docs-folder")["listed_at"]
    rows = store.sigs("docs-folder")
    move_folder

    bundle.command("/knowledge")

    source = catalog.source("docs-folder")
    expect(source["location"]).to eq(File.join(new, "docs"))
    expect(source["listed_at"]).to eq(listed_at)
    expect(source["refreshed_at"]).to be_nil
    expect(store.sigs("docs-folder")).to eq(rows)
  end

  it "follows the root before an add" do
    add_folder(File.join(old, "docs"), "docs-folder")
    move_folder
    FileUtils.mkdir_p(File.join(new, "other"))
    File.write(File.join(new, "other", "other.md"), "zebra other\n")

    bundle.tool("knowledge_add", kind: "folder", location: File.join(new, "other"), max_age: "never", name: "other-folder")

    expect(catalog.load["root"]).to eq(new)
    expect(catalog.source("docs-folder")["location"]).to eq(File.join(new, "docs"))
  end

  it "derives a note-only root and writes root even when nothing moved" do
    bundle.command("/knowledge")
    expect(catalog.load["root"]).to eq(old)
    move_folder

    bundle.command("/knowledge")

    expect(catalog.load["root"]).to eq(new)
    expect(catalog.load["notes"]).to include("project-docs: #{new} has no git work tree, so its docs aren't a default source")
  end

  it "leaves a copied project with a real old folder unchanged and preserves unknown keys" do
    add_folder(File.join(old, "docs"), "docs-folder")
    catalog.update { |data| data["future"] = "keep" }
    FileUtils.cp_r(old, new)
    claim_root(new)
    bundle.set(cwd: new)
    before = File.read(catalog.path)

    bundle.command("/knowledge")

    expect(File.read(catalog.path)).to eq(before)
    expect(catalog.load["root"]).to eq(old)
    expect(catalog.load["future"]).to eq("keep")
  end

  it "moves through a symlink at the old root" do
    add_folder(File.join(old, "docs"), "docs-folder")
    move_folder
    File.symlink(new, old)

    bundle.command("/knowledge")

    expect(catalog.load["root"]).to eq(new)
    expect(catalog.source("docs-folder")["location"]).to eq(File.join(new, "docs"))
  end

  it "skips a new location already used by another source" do
    add_folder(File.join(old, "docs"), "old-docs")
    FileUtils.mkdir_p(File.join(new, "docs"))
    File.write(File.join(new, "docs", "other.md"), "zebra other\n")
    mark(new)
    add_folder(File.join(new, "docs"), "new-docs")
    claim_root(new)
    FileUtils.rm_rf(old)
    bundle.set(cwd: new)

    bundle.command("/knowledge")

    expect(catalog.source("old-docs")["location"]).to eq(File.join(old, "docs"))
    expect(catalog.source("new-docs")["location"]).to eq(File.join(new, "docs"))
    expect(catalog.load["root"]).to eq(new)
  end

  it "does not treat a sibling with the old root's prefix as its child" do
    add_folder(File.join(old, "docs"), "docs-folder")
    FileUtils.mkdir_p("#{old}2/docs")
    File.write("#{old}2/docs/other.md", "zebra sibling\n")
    add_folder("#{old}2/docs", "sibling-folder")
    move_folder

    bundle.command("/knowledge")

    expect(catalog.source("sibling-folder")["location"]).to eq("#{old}2/docs")
  end

  it "warns once per worker for a missing folder, with no date when never refreshed" do
    make_missing
    bundle.set(declared_tools: [])

    2.times { search("zebra") }

    expect(warnings.size).to eq(1)
    expect(warnings.first.level).to eq(:warn)
    expect(warnings.first.text).to include(File.join(old, "docs"), "/toolkit add knowledge_remove")
    expect(warnings.first.text).not_to include(" as of ")
  end

  it "does not warn on a participant's turn" do
    make_missing
    bundle.set(turn_author: "p:p_0123abcd", declared_tools: [])

    search("zebra")

    expect(warnings).to be_empty
  end

  it "does not ask to declare a remove tool that is already declared" do
    make_missing
    bundle.set(declared_tools: ["knowledge_remove"])

    search("zebra")

    expect(warnings.size).to eq(1)
    expect(warnings.first.text).to include("Remove it with knowledge_remove")
    expect(warnings.first.text).not_to include("/toolkit add knowledge_remove")
  end
end
