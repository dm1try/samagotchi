# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "spec_helper"
require "samagotchi/plugin/context"
require "samagotchi/project_init"

# ctx.project: the project the session's folder belongs to, as chi's
# memories find it (MemoryPaths.lookup), with chi's dirs and the secret
# checks a reader of other folders needs.
RSpec.describe Samagotchi::Plugin::Context, "#project" do
  def git(*args)
    out, status = Open3.capture2e("git", "-c", "user.name=x", "-c", "user.email=x@x", "-c", "init.defaultBranch=main", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?
  end

  around do |example|
    Dir.mktmpdir("ctx-project") do |tmp|
      @tmp = File.realpath(tmp)
      config = File.join(@tmp, "config")
      @env = { "XDG_CONFIG_HOME" => config, "XDG_STATE_HOME" => File.join(@tmp, "state") }
      with_env(@env) { example.run }
    end
  end

  def with_env(env)
    before = env.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    env.each { |key, value| ENV[key] = value }
    yield
  ensure
    before.each { |key, value| ENV[key] = value }
  end

  def ctx_in(dir)
    cwd = [dir]
    context = described_class.new(bundle: "knowledge", label: "plugin.rb", settings: {},
                                  host: Samagotchi::Plugin::Host.new(cwd: -> { cwd.first }))
    [context, cwd]
  end

  let(:memories) { File.join(@tmp, "config", "samagotchi", "memories") }

  it "is a git repository's main checkout, with its memories key and dirs, for the repo, a subfolder and a linked worktree" do
    repo = File.join(@tmp, "repo")
    git("init", "-q", repo)
    git("-C", repo, "commit", "-q", "--allow-empty", "-m", "init")
    worktree = File.join(@tmp, "repo-wt")
    git("-C", repo, "worktree", "add", "-q", "-b", "wt", worktree)
    FileUtils.mkdir_p(File.join(repo, "docs"))

    projects = [repo, File.join(repo, "docs"), worktree].map { |dir| ctx_in(dir).first.project }
    expect(projects.map(&:kind).uniq).to eq([:git])
    expect(projects.map(&:root).uniq).to eq([repo])
    expect(projects.map(&:key).uniq).to eq([Samagotchi::MemoryPaths.key_for_root(repo)])
    project = projects.first
    expect(project.memories_dir).to eq(File.join(memories, "projects", project.key))
    expect(project.memories_dir).to eq(Samagotchi::MemoryPaths.scope_dir("project", cwd: worktree))
    expect(project.system_memories_dir).to eq(memories)
    expect(project).to be_frozen
  end

  it "is a marked folder by its marker's id" do
    marked = File.join(@tmp, "notes")
    FileUtils.mkdir_p(File.join(marked, ".chi"))
    File.write(File.join(marked, ".chi", "project.yml"), "id: notes-1a2b3c4d\n")

    project = ctx_in(marked).first.project
    expect([project.kind, project.root, project.project_id, project.key])
      .to eq([:marker, marked, "notes-1a2b3c4d", "notes-1a2b3c4d"])
    expect(project.memories_dir).to eq(File.join(memories, "projects", "notes-1a2b3c4d"))
  end

  it "is none outside any project: no root, no key, the folder's own project memories as the memory tools use them" do
    plain = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }

    project = ctx_in(plain).first.project
    expect([project.kind, project.root, project.key]).to eq([:none, nil, nil])
    expect(project.memories_dir).to eq(Samagotchi::MemoryPaths.scope_dir("project", cwd: plain))
  end

  it "is looked up again when the session's folder changes" do
    plain = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
    repo = File.join(@tmp, "repo")
    git("init", "-q", repo)
    context, cwd = ctx_in(plain)
    first = context.project
    expect(context.project).to eq(first)
    cwd[0] = repo
    expect(context.project.root).to eq(repo)
  end

  it "is the marked project once `chi project init` ran in the session's folder" do
    plain = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
    context, = ctx_in(plain)
    expect(context.project.kind).to eq(:none)

    id = Samagotchi::ProjectInit.adopt(plain, home: File.join(@tmp, "home")).id

    expect([context.project.kind, context.project.root, context.project.key]).to eq([:marker, plain, id])
    expect(context.project.memories_dir).to eq(Samagotchi::MemoryPaths.scope_dir("project", cwd: plain))
  end

  # The memory tools go by the worker's own folder, whose path has no link in it.
  it "has the memory tools' folder for a session folder reached through a symlink: outside any project, or into a repository" do
    plain = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
    repo = File.join(@tmp, "repo")
    git("init", "-q", repo)
    docs = File.join(repo, "docs").tap { |dir| FileUtils.mkdir_p(dir) }

    { plain => "to-plain", docs => "to-docs" }.each do |dir, name|
      link = File.join(@tmp, name).tap { |path| File.symlink(dir, path) }
      expect(ctx_in(link).first.project.memories_dir).to eq(Dir.chdir(link) { Samagotchi::MemoryPaths.scope_dir("project") })
    end
  end

  it "has the folder's path as given when the folder is gone" do
    gone = File.join(@tmp, "gone")
    expect(ctx_in(gone).first.project.memories_dir).to eq(Samagotchi::MemoryPaths.scope_dir("project", cwd: gone))
  end

  describe "its secret checks" do
    let(:project) { ctx_in(@tmp).first.project }

    it "names chi's own dirs, and refuses them and the home secret dirs as a root, as given or through a symlink" do
      expect(project.chi_dirs).to include(File.join(@tmp, "state", "samagotchi"), File.join(@tmp, "config", "samagotchi"))
      expect(project.secret_root?(File.join(Dir.home, ".ssh"))).to be(true)
      expect(project.secret_root?(File.join(@tmp, "config", "samagotchi", "memories"))).to be(true)
      expect(project.secret_root?(File.join(@tmp, "state", "samagotchi", "sessions"))).to be(true)
      link = File.join(@tmp, "innocent")
      File.symlink(File.join(@tmp, "config", "samagotchi").tap { |dir| FileUtils.mkdir_p(dir) }, link)
      expect(project.secret_root?(link)).to be(true)
      expect(project.secret_root?(File.join(@tmp, "docs"))).to be(false)
    end

    it "judges a file inside an allowed folder by its name only" do
      %w[.env .env.local docs/credentials.json .git/config config/secrets.yml keys/server.pem .docker/config.json]
        .each { |path| expect(project.secret_name?(path)).to be(true), path }
      %w[docs/sso.md README.md lib/config.rb].each { |path| expect(project.secret_name?(path)).to be(false), path }
    end
  end
end
