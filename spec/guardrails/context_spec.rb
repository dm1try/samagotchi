# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "samagotchi/guardrails"
require "samagotchi/guardrails/parent_policy"
require "samagotchi/tools/builtins"

RSpec.describe Samagotchi::Guardrails::Context do
  around do |example|
    Dir.mktmpdir("guard-ctx") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  def git(*args) = system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL)

  it "has no repo root or branch outside a repo" do
    ctx = described_class.new(cwd: @dir)
    expect(ctx.repo_root).to be_nil
    expect(ctx.branch).to be_nil
  end

  it "finds the repo root and branch, also from a subdirectory" do
    git("init", "-q", "-b", "trunk")
    git("-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "--allow-empty", "-m", "x")
    sub = File.join(@dir, "a", "b").tap { |d| FileUtils.mkdir_p(d) }
    ctx = described_class.new(cwd: sub)
    expect([ctx.repo_root, ctx.branch]).to eq([@dir, "trunk"])
  end

  it "finds the root of a repo with no commits yet" do
    git("init", "-q")
    expect(described_class.new(cwd: @dir).repo_root).to eq(@dir)
  end

  describe "hooks_dirs" do
    def commit(dir = @dir)
      system("git", "-C", dir, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "--allow-empty", "-m", "x", exception: true)
    end

    def hooks_dirs(cwd = @dir) = described_class.new(cwd: cwd).hooks_dirs

    # A user's global git config with this core.hooksPath, during the block.
    def hooks_path(path, &)
      config = File.join(@dir, "gitconfig")
      File.write(config, "[core]\n\thooksPath = \"#{path}\"\n")
      with_env("GIT_CONFIG_GLOBAL" => config, &)
    end

    it "is the repo's .git/hooks, from a subdirectory too, and empty outside a repo" do
      expect(hooks_dirs).to eq([])
      git("init", "-q")
      sub = File.join(@dir, "a").tap { |d| FileUtils.mkdir_p(d) }
      expect(hooks_dirs(sub)).to eq([File.join(@dir, ".git", "hooks")])
    end

    it "is the main checkout's hooks in a linked worktree (.git is a file there), beside core.hooksPath's" do
      git("init", "-q")
      commit
      worktree = File.join(@dir, "wt")
      git("worktree", "add", "-q", worktree)
      own = File.join(@dir, ".git", "hooks")
      expect(hooks_dirs(worktree)).to eq([own])
      hooks_path("/opt/team-hooks") { expect(hooks_dirs(worktree)).to eq(["/opt/team-hooks", own]) }
    end

    it "is the submodule's own hooks in a submodule, beside core.hooksPath's" do
      lib = File.join(@dir, "lib")
      app = File.join(@dir, "app")
      [lib, app].each do |dir|
        system("git", "init", "-q", dir, exception: true)
        commit(dir)
      end
      system("git", "-C", app, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", lib, "vendor/lib", exception: true)
      hooks_path("/opt/team-hooks") do
        expect(hooks_dirs(File.join(app, "vendor", "lib"))).to eq(["/opt/team-hooks", File.join(app, ".git", "modules", "vendor/lib", "hooks")])
      end
    end

    it "is core.hooksPath's folder and the repo's own, which a hooksPath script may call" do
      git("init", "-q")
      git("config", "core.hooksPath", "my-hooks")
      expect(hooks_dirs).to eq([File.join(@dir, "my-hooks"), File.join(@dir, ".git", "hooks")])
    end

    # /dev/null and an empty value are ways to switch hooks off.
    it "leaves out a core.hooksPath that is no folder, or that holds the whole work tree" do
      git("init", "-q")
      own = [File.join(@dir, ".git", "hooks")]
      ["/dev/null", "", ".", @dir, File.dirname(@dir)].each { |path| hooks_path(path) { expect(hooks_dirs).to eq(own), path } }
    end

    it "asks git once for both folders" do
      git("init", "-q")
      commit
      allow(Open3).to receive(:capture2e).and_call_original
      ctx = described_class.new(cwd: @dir)
      3.times { [ctx.hooks_dirs, ctx.repo, ctx.repo_root] }
      expect(Open3).to have_received(:capture2e).once
    end
  end

  # Tools inherit chi's environment on purpose, so what chi was started with
  # decides where a tool's git acts: the card and the rules must judge that repo.
  describe "under a GIT_DIR around chi" do
    let(:proj) { File.join(@dir, "proj") }
    let(:other) { File.join(@dir, "other") }
    let(:rules) do
      doc = YAML.safe_load_file(File.expand_path("../../lib/samagotchi/bundles/guardrails/guardrails/rules.yml", __dir__))
      ->(mode) { Samagotchi::Guardrails::Rules.new(Samagotchi::Guardrails::Rules.parse(doc["rules"], source: "b"), mode: mode) }
    end

    before do
      [proj, other].each do |dir|
        system("git", "init", "-q", "-b", File.basename(dir), dir, exception: true)
        system("git", "-C", dir, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "--allow-empty", "-m", "x", exception: true)
      end
    end

    def verdict(ctx, command, mode: "auto")
      call = { name: "execute", content: command }
      v = Samagotchi::Guardrails::Verdict.new(call: call)
      v.context = ctx
      v.targets = Samagotchi::Guardrails::Targets.for(call, ctx)
      rules.call(mode).check(v)
    end

    it "names on the git push card the repo the tool's git acts on" do
      with_env("GIT_DIR" => File.join(other, ".git"), "GIT_WORK_TREE" => other) do
        ctx = described_class.new(cwd: proj)
        question = Samagotchi::Guardrails::Approval.payload(verdict(ctx, "git push origin main"))[:question]
        tool_git = Samagotchi::Tools::Execute.call("git rev-parse --show-toplevel", cwd: proj)

        expect(question).to include("(repo other, branch other)")
        expect(ctx.repo_root).to eq(other)
        expect(tool_git).to include(other)
      end
    end

    it "keeps asking for a strict commit outside the session's folder" do
      with_env("GIT_DIR" => File.join(other, ".git"), "GIT_WORK_TREE" => other) do
        expect(verdict(described_class.new(cwd: proj), "git commit -am x", mode: "strict")).to be_ask
      end
    end

    it "keeps a write into the hooks of a dotfiles GIT_DIR asking, from a folder in no repo" do
      dotfiles = File.join(@dir, ".dotfiles")
      plain = File.join(@dir, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
      system("git", "init", "-q", "--bare", dotfiles, exception: true)

      with_env("GIT_DIR" => dotfiles, "GIT_WORK_TREE" => plain) do
        ctx = described_class.new(cwd: plain)
        expect(ctx.hooks_dirs).to eq([File.join(dotfiles, "hooks")])
        expect(verdict(ctx, "echo x > #{File.join(dotfiles, "hooks", "pre-commit")}")).to be_ask
      end
    end
  end

  it "asks git once per directory" do
    gitinfo = Samagotchi::Guardrails::GitInfo.new
    allow(Open3).to receive(:capture2e).and_call_original
    ctx = described_class.new(cwd: @dir, git: gitinfo)
    3.times { ctx.repo_root; ctx.branch }
    expect(Open3).to have_received(:capture2e).at_most(2).times
  end

  it "defaults to non_interactive and lists its fields in to_h" do
    ctx = described_class.new(cwd: @dir, session_id: "s1", origin: { client_id: "web:1" })
    expect(ctx.to_h).to eq(cwd: @dir, repo_root: nil, branch: nil, session_id: "s1",
                           interface: :non_interactive, origin: { client_id: "web:1" })
  end
end

RSpec.describe Samagotchi::Guardrails::Targets do
  around do |example|
    Dir.mktmpdir("guard-tgt") do |dir|
      @dir = File.realpath(dir)
      system("git", "-C", @dir, "init", "-q", out: File::NULL, err: File::NULL)
      example.run
    end
  end

  let(:context) { Samagotchi::Guardrails::Context.new(cwd: @dir) }

  def targets(call) = described_class.for(call, context)

  it "takes execute's command and resolves a relative cwd against the context cwd" do
    FileUtils.mkdir_p(File.join(@dir, "sub"))
    t = targets(name: "execute", content: "git push", cwd: "sub")
    expect([t.command, t.cwd, t.repo_root, t.paths]).to eq(["git push", File.join(@dir, "sub"), @dir, []])
    expect(t).to be_shell
  end

  describe "a plugin tool: its entry's targets:" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |r|
        r.register("save_note", schema: {}, handler: ->(*) { "" }, source: "notes",
                                targets: ->(call) { { "paths" => [call[:args]["path"]], cwd: call[:args]["cwd"] } })
        r.register("run_it", schema: {}, handler: ->(*) { "" }, source: "runner",
                             targets: ->(call) { { command: call[:args]["cmd"] } })
        r.register("broken", schema: {}, handler: ->(*) { "" }, source: "x", targets: ->(_) { raise "nope" })
        r.register("plain", schema: {}, handler: ->(*) { "" }, source: "x")
      end
    end

    def targets(call) = described_class.for(call, context, registry: registry)

    it "resolves its paths against its cwd, or the context's" do
      FileUtils.mkdir_p(File.join(@dir, "sub"))
      t = targets(name: "save_note", args: { "path" => "n.md" })
      expect([t.paths, t.cwd, t.command]).to eq([[File.join(@dir, "n.md")], @dir, nil])
      t = targets(name: "save_note", args: { "path" => "n.md", "cwd" => "sub" })
      expect([t.paths, t.cwd]).to eq([[File.join(@dir, "sub", "n.md")], File.join(@dir, "sub")])
      expect(targets(name: "save_note", args: { "path" => "/etc/x" })).to be_outside_repo
    end

    it "treats a plugin target command as a shell call" do
      t = targets(name: "run_it", args: { "cmd" => "git push" })
      expect([t.command, t.paths]).to eq(["git push", []])
      expect(t).to be_shell
    end

    it "is nothing for a tool without targets:, one that raises, or no registry" do
      [targets(name: "plain", args: {}), targets(name: "broken", args: {}),
       described_class.for({ name: "save_note", args: { "path" => "n.md" } }, context)].each do |t|
        expect([t.command, t.paths, t.cwd]).to eq([nil, [], @dir])
      end
    end
  end

  it "treats task_create as a shell tool, defaulting the cwd to the context's" do
    t = targets(name: "task_create", content: "sleep 1")
    expect([t.command, t.cwd]).to eq(["sleep 1", @dir])
    expect(t).to be_shell
  end

  it "resolves write/edit paths and read's content path like the tools do" do
    expect(targets(name: "write", path: "a/b.txt", content: "x").paths).to eq([File.join(@dir, "a/b.txt")])
    expect(targets(name: "edit", path: "~/x.txt", content: "x").paths).to eq([File.expand_path("~/x.txt")])
    expect(targets(name: "read", content: "../up.txt").paths).to eq([File.expand_path("../up.txt", @dir)])
  end

  it "says whether a path leaves the repo" do
    expect(targets(name: "write", path: "in.txt")).not_to be_outside_repo
    expect(targets(name: "write", path: "../out.txt")).to be_outside_repo
    expect(targets(name: "write", path: "#{@dir}-sibling/x")).to be_outside_repo
  end

  it "doesn't count a memory's file as leaving the repo (write/edit there is what memory_write does)" do
    project = Samagotchi::Tools::MemoryRead.memories_dir("project")
    system = Samagotchi::Tools::MemoryRead.memories_dir("system")
    expect(targets(name: "edit", path: File.join(project, "skill_release.md"))).not_to be_outside_repo
    expect(targets(name: "write", path: File.join(system, "notes.qwen.md"))).not_to be_outside_repo
    [File.join(project, "index.md"), File.join(system, ".bundles", "x", "manifest.md"),
     File.join(system, "notes.txt"), File.join(File.dirname(system), "config.yml")].each do |path|
      expect(targets(name: "write", path: path)).to be_outside_repo, path
    end
  end

  it "uses the cwd as the boundary outside a repo" do
    Dir.mktmpdir("guard-norepo") do |plain|
      plain = File.realpath(plain)
      ctx = Samagotchi::Guardrails::Context.new(cwd: plain)
      expect(described_class.for({ name: "write", path: "x" }, ctx)).not_to be_outside_repo
      expect(described_class.for({ name: "write", path: "/etc/x" }, ctx)).to be_outside_repo
    end
  end

  it "resolves memory_write to the .md file it writes, and an overlay's with the model key" do
    dir = Samagotchi::Tools::MemoryRead.memories_dir("project")
    t = described_class.for({ name: "memory_write", path: "notes", scope: "project" }, context)
    expect(t.paths).to eq([File.expand_path("notes.md", dir)])
    t = described_class.for({ name: "memory_write", path: "notes", scope: "project", current_model_only: "true" },
                            context, model_key: "qwen")
    expect(t.paths).to eq([File.expand_path("notes.qwen.md", dir)])
  end

  it "has no paths for an invalid memory_write" do
    expect(targets(name: "memory_write", path: "x", scope: "bogus").paths).to eq([])
  end
end
