# frozen_string_literal: true

require "fileutils"
require "open3"
require "samagotchi/testing/rspec"

# The knowledge bundle's adapters: what a folder source and the memories
# source list and read (no sqlite3 needed).
RSpec.describe "The knowledge bundle's adapters", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir, host: { cwd: repo }) }
  let(:ns) { bundle.namespace::Plugin }
  let(:project) { bundle.ctx.project }
  let(:repo) { File.join(sandbox.root, "repo").tap { |dir| git_repo(dir) } }

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=x", "-c", "user.email=x@x", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?
  end

  def git_repo(dir)
    FileUtils.mkdir_p(dir)
    git(dir, "init", "-q", "-b", "main")
  end

  def write(dir, rel, text = "text of #{rel}\n")
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def keys(adapter) = adapter.items.map(&:key)

  describe "a folder" do
    it "lists a work tree's tracked files only, never a symlink, a secret's name or a file over the cap" do
      %w[docs/sso.md docs/credentials.json config/.env.yml lib/a.rb README.md notes.bin].each { |rel| write(repo, rel) }
      write(repo, "big.md", "x" * (ns::FolderAdapter::MAX_FILE_BYTES + 1))
      File.symlink(File.join(Dir.home, ".ssh"), File.join(repo, "docs", "keys.md"))
      git(repo, "add", "-A")
      write(repo, "docs/untracked.md")

      adapter = ns::FolderAdapter.new(repo, project: project)
      expect(keys(adapter)).to eq(%w[README.md docs/sso.md lib/a.rb])
      expect(adapter.skipped).to eq(secret: 2, symlink: 1, large: 1, capped: 0)
    end

    it "reads the project's docs alone with DOCS_INCLUDE, and nothing at a root with no work tree" do
      %w[docs/a.md AGENTS.md lib/a.rb CHANGELOG.md docs/x.txt].each { |rel| write(repo, rel) }
      git(repo, "add", "-A")
      docs = ns::FolderAdapter.new(repo, project: project, include: ns::FolderAdapter::DOCS_INCLUDE, tracked_only: true)
      expect(keys(docs)).to eq(%w[AGENTS.md CHANGELOG.md docs/a.md docs/x.txt])

      bare = File.join(sandbox.root, "bare.git")
      Open3.capture2e("git", "init", "-q", "--bare", bare)
      expect(ns::FolderAdapter.work_tree?(bare)).to be(false)
      expect(ns::FolderAdapter.new(bare, project: project, tracked_only: true).items).to eq([])
    end

    it "never runs a copied repository's own core.fsmonitor command" do
      write(repo, "a.md")
      git(repo, "add", "-A")
      marker = File.join(sandbox.root, "fsmonitor-ran")
      git(repo, "config", "core.fsmonitor", "touch #{marker}; false #")

      expect(keys(ns::FolderAdapter.new(repo, project: project))).to eq(%w[a.md])
      expect(File.exist?(marker)).to be(false)
    end

    it "walks a folder outside git, skipping dot folders, node_modules and a symlinked folder; caps the count" do
      notes = File.join(sandbox.root, "notes")
      %w[a.md b.md .hidden/c.md node_modules/d.md sub/e.md].each { |rel| write(notes, rel) }
      FileUtils.mkdir_p(File.join(sandbox.root, "elsewhere"))
      write(sandbox.root, "elsewhere/f.md")
      File.symlink(File.join(sandbox.root, "elsewhere"), File.join(notes, "linked"))

      expect(keys(ns::FolderAdapter.new(notes, project: project))).to eq(%w[a.md b.md sub/e.md])
      capped = ns::FolderAdapter.new(notes, project: project, max_files: 2)
      expect(keys(capped)).to eq(%w[a.md b.md])
      expect(capped.skipped[:capped]).to eq(1)
    end

    it "reads a file's text scrubbed to UTF-8, nil for a binary one, by include and exclude globs" do
      notes = File.join(sandbox.root, "notes")
      write(notes, "bad.md", "caf\xC3\xA9 \xFF ok".b)
      write(notes, "bin.md", "a\0b")
      write(notes, "skip/x.md")
      adapter = ns::FolderAdapter.new(notes, project: project, exclude: ["skip/**"])
      items = adapter.items.to_h { |item| [item.key, item] }
      expect(items.keys).to eq(%w[bad.md bin.md])
      expect(adapter.text(items["bad.md"])).to eq("café  ok")
      expect(adapter.text(items["bin.md"])).to be_nil
      expect(items["bad.md"].sig).to match(/\A\d+:\d+\z/)
    end

    it "lists a folder under the state dir file by file (the names alone are judged inside a root)" do
      under_state = File.join(File.dirname(sandbox.state_dir), "elsewhere")
      write(under_state, "a.md")
      expect(keys(ns::FolderAdapter.new(under_state, project: project))).to eq(["a.md"])
    end

    it "refuses /, the home folder and above it, chi's own dirs and memories, and a secret root" do
      refusal = ->(dir) { ns::FolderAdapter.refusal(dir, project: project) }
      FileUtils.mkdir_p(File.join(Dir.home, ".ssh"))
      FileUtils.mkdir_p(project.system_memories_dir)
      expect(refusal.call("/")).to include("is /")
      expect(refusal.call(Dir.home)).to include("holds the home folder")
      expect(refusal.call(File.dirname(Dir.home))).to include("holds the home folder")
      expect(refusal.call(sandbox.state_dir.tap { |dir| FileUtils.mkdir_p(dir) })).to include("chi's own data")
      expect(refusal.call(project.system_memories_dir)).to include("chi's own data")
      expect(refusal.call(File.join(Dir.home, ".ssh"))).to include("holds secrets")
      expect(refusal.call(repo)).to be_nil
      expect(refusal.call(File.join(repo, "nope"))).to include("is not a folder")
    end
  end

  describe "the chunker" do
    it "starts a chunk at a markdown heading, titled with the file and the heading, and cuts at MAX on line ends" do
      text = "intro\n# Setup\nstep one\n## Login\n#{"a line of text\n" * 200}"
      chunks = ns::Chunker.chunks(text, name: "guide.md")
      expect(chunks.first).to eq(title: "guide.md", body: "intro", line: 1)
      expect(chunks[1]).to eq(title: "guide.md · Setup", body: "# Setup\nstep one", line: 2)
      expect(chunks.drop(2).map { |chunk| chunk[:title] }.uniq).to eq(["guide.md · Login"])
      expect(chunks.map { |chunk| chunk[:body].length }.max).to be <= ns::Chunker::MAX
      expect(chunks[3][:line]).to be > 4
    end

    it "reads `# ` as a comment in a code or text file, not a heading" do
      chunks = ns::Chunker.chunks("# frozen_string_literal: true\nputs 1\n", name: "a.rb")
      expect(chunks).to eq([{ title: "a.rb", body: "# frozen_string_literal: true\nputs 1", line: 1 }])
    end
  end

  describe "the memories" do
    it "lists the project's and the system memory files from ctx.project's dirs, overlays by their memory's name" do
      sandbox.write_memory("handoff_x", "# handoff\nsso retry\n", scope: "project", cwd: repo)
      sandbox.write_memory("notes", "system notes\n", scope: "system")
      File.write(File.join(project.system_memories_dir, "notes.gemma4.md"), "overlay\n")
      FileUtils.mkdir_p(File.join(project.memories_dir, ".trash"))
      File.write(File.join(project.memories_dir, ".trash", "old.md"), "gone\n")

      adapter = ns::MemoriesAdapter.new("project" => project.memories_dir, "system" => project.system_memories_dir)
      items = adapter.items
      expect(items.map(&:key)).to eq(%w[project:handoff_x.md system:notes.gemma4.md system:notes.md])
      expect(items.map(&:ptr)).to eq(["memory_read handoff_x project", "memory_read notes system",
                                      "memory_read notes system"])
      expect(adapter.text(items.first)).to include("sso retry")
    end
  end
end
