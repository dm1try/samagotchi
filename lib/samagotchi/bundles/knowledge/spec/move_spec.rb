# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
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

  def script_sessions(saved)
    bundle.sessions.on(:list) do |changed_since:|
      saved.map { |id, session| { id: id, title: session[:title], updated_at: session[:updated_at], archived: false } }
           .select { |row| changed_since.nil? || Time.iso8601(row[:updated_at]) > changed_since }
    end
    bundle.sessions.on(:present_ids) { saved.keys }
    bundle.sessions.on(:read) { |id| { id: id, messages: saved.fetch(id)[:messages] } }
  end

  def make_missing(refreshed_at: nil)
    add_folder(File.join(old, "docs"), "docs-folder")
    catalog.update do |data|
      source = data["sources"].find { |entry| entry["name"] == "docs-folder" }
      source.merge!("last_error" => "missing folder", "refreshed_at" => refreshed_at)
    end
    FileUtils.rm_rf(File.join(old, "docs"))
  end

  def warnings = bundle.notices.select { |notice| notice.text.start_with?("source ") }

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

  it "refreshes a moved project's sessions source and keeps the old session's rows" do
    old_id = "aaaaaaaa-0000-4000-8000-000000000001"
    new_id = "bbbbbbbb-0000-4000-8000-000000000002"
    saved = {
      old_id => { title: "old", updated_at: "2026-11-20T10:00:00.000Z",
                  messages: [{ role: "user", content: "old zebra" }] },
      new_id => { title: "new", updated_at: "2026-11-20T10:00:00.000Z",
                  messages: [{ role: "user", content: "new giraffe" }] }
    }
    script_sessions(saved)
    bundle.tool("knowledge_add", kind: "chi", location: "sessions", max_age: "1h")
    expect(store.sigs("chi-sessions")).to have_key(old_id)
    move_folder
    saved[new_id][:updated_at] = (Time.now + 60).utc.iso8601(3)
    saved[new_id][:messages] = [{ role: "user", content: "new giraffe after move" }]
    catalog.update do |data|
      data["sources"].find { |source| source["name"] == "chi-sessions" }["refreshed_at"] = 0
    end

    out = search("after move")

    expect(bundle.sessions.calls_to(:list).size).to be > 1
    expect(store.sigs("chi-sessions").keys).to include(old_id, new_id)
    expect(out).to include("new giraffe")
  end

  it "refreshes a moved project's context source and keeps the old session's rows" do
    old_id = "aaaaaaaa-0000-4000-8000-000000000001"
    new_id = "bbbbbbbb-0000-4000-8000-000000000002"
    rows = [{ name: "old", scope: "session", session_id: old_id, hint: nil,
              revision: "1", fetched_at: nil, text: "old zebra" }]
    allow(bundle.ctx.context).to receive(:snapshots) { rows }
    bundle.tool("knowledge_add", kind: "chi", location: "context", max_age: "1h")
    expect(store.sigs("chi-context")).to have_key("session:#{old_id}/old")
    move_folder
    rows = [rows.first, { name: "new", scope: "session", session_id: new_id, hint: nil,
                          revision: "1", fetched_at: nil, text: "new giraffe after move" }]
    catalog.update do |data|
      data["sources"].find { |source| source["name"] == "chi-context" }["refreshed_at"] = 0
    end

    out = search("after move")

    expect(store.sigs("chi-context").keys).to include("session:#{old_id}/old", "session:#{new_id}/new")
    expect(out).to include("new giraffe")
  end

  it "does not follow a new location that is a symlink outside the project" do
    add_folder(File.join(old, "docs"), "docs-folder")
    move_folder
    outside = File.join(root, "outside")
    FileUtils.mkdir_p(outside)
    File.write(File.join(outside, "outside.md"), "zebra outside\n")
    FileUtils.rm_rf(File.join(new, "docs"))
    File.symlink(outside, File.join(new, "docs"))

    bundle.command("/knowledge")

    expect(catalog.source("docs-folder")["location"]).to eq(File.join(old, "docs"))
    expect(catalog.load["root"]).to eq(new)
  end

  it "warns once per worker for a missing folder that was never refreshed" do
    make_missing
    bundle.set(declared_tools: [])

    2.times { search("zebra") }

    expect(warnings.size).to eq(1)
    expect(warnings.first.level).to eq(:warn)
    expect(warnings.first.text).to eq(
      "source docs-folder: folder #{File.join(old, "docs")} is gone, nothing from it is indexed. " \
      "Ask chi to remove it, and to add the new path if it moved. " \
      "(chi needs its tools for that: /toolkit add knowledge_remove knowledge_add)"
    )
  end

  it "does not warn on a participant's turn" do
    make_missing
    bundle.set(turn_author: "p:p_0123abcd", declared_tools: [])

    search("zebra")

    expect(warnings).to be_empty
  end

  it "uses the results date and omits toolkit help when knowledge_remove is declared" do
    make_missing(refreshed_at: Time.utc(2026, 12, 12, 12).to_i)
    bundle.set(declared_tools: ["knowledge_remove"])

    search("zebra")

    expect(warnings.size).to eq(1)
    expect(warnings.first.text).to eq(
      "source docs-folder: folder #{File.join(old, "docs")} is gone, results are from 12 Dec 2026. " \
      "Ask chi to remove it, and to add the new path if it moved."
    )
    expect(warnings.first.text).not_to include("missing folder", "last refresh")
  end
end
