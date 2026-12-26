# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "open3"

# What the memory-history plugin commits, with real git on the sandbox's
# memories: the hooks fired one by one (#write is a memory_write between its
# two hooks), then whole turns.
RSpec.describe "The memory-history bundle's commits", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:memories) { sandbox.memory_dir }
  let(:data_dir) { sandbox.data_dir("memory-history") }
  let(:repo) { File.join(data_dir, "history.git") }

  before { sandbox.write_memory("old", "from before\n") }

  def git(*args, dir: repo)
    out, status = Open3.capture2e("git", "--git-dir=#{dir}", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  # The commits, oldest first: {source, files, lines}.
  def commits
    git("log", "--reverse", "--name-only", "--format=%x1e%b%x1f").split("\x1e").drop(1).map do |record|
      body, files = record.split("\x1f")
      lines = body.lines(chomp: true).reject(&:empty?).to_h { |line| line.split(": ", 2) }
      { source: lines.delete("Source"), files: files.split("\n").reject(&:empty?).sort, lines: lines }
    end
  end

  def sources = commits.map { |commit| commit[:source] }

  def text_at(revision, path) = git("show", "#{revision}:#{path}")

  def edit(name, text) = File.write(File.join(memories, "#{name}.md"), text)

  # One tool call as chi runs it, the tool's work in the block.
  def tool(name, plugin: bundle, id: "t1", status: "ok", **call)
    call = { name: name, **call }
    plugin.tool_call(call)
    yield
    plugin.fire(:after_tool_call, tool: name, status: status, call: call, result: "", output: "", tool_id: id)
  end

  def write(name, text, plugin: bundle, scope: "system", **)
    tool("memory_write", plugin: plugin, path: name, content: text, scope: scope, **) { sandbox.write_memory(name, text, scope: scope) }
  end

  # The memory +name+, there but not readable.
  def lock_memory(name)
    path = File.join(memories, "#{name}.md")
    File.chmod(0o000, path)
    skip "this user reads a file without read rights (root)" if File.readable?(path)
  end

  def turn(plugin: bundle)
    plugin.fire(:before_turn)
    yield if block_given?
    plugin.fire(:after_turn, status: "completed")
  end

  it "starts with one commit of everything, then commits a memory_write with who made it" do
    turn { write("notes", "one\n") }

    expect(commits).to eq([
      { source: "start", files: %w[index.md old.md], lines: { "Seen-by-session" => "test-session" } },
      { source: "tool", files: %w[index.md notes.md],
        lines: { "Session" => "test-session", "Model" => "test:model", "Tool" => "memory_write", "Tool-Id" => "t1", "Author" => "owner" } }
    ])
    expect(git("log", "-1", "--format=%s")).to eq("tool: memory_write notes.md\n")
    expect(bundle.notices).to be_empty
    records = sandbox.log_records("memory_history_commit").map(&:fields)
    expect(records.map { |fields| fields["source"] }).to eq(%w[start tool])
    expect(records.last["ms"].to_i).to be > 0
    expect(git("rev-parse", "HEAD")).to start_with(records.last["commit"])
  end

  it "names whose turn it was when it is not the owner's" do
    bundle.set(turn_author: "p:p_0123abcd")
    turn { write("notes", "one\n") }
    expect(commits.last[:lines]).to include("Author" => "p:p_0123abcd")
  end

  it "says who saw a shell command's change at the turn's end" do
    turn { edit("old", "by sed\n") }
    expect(commits.last).to eq(source: "turn", files: ["old.md"],
                               lines: { "Seen-by-session" => "test-session", "Seen-by-model" => "test:model" })
  end

  it "commits a hand edit between two turns at the next one's start, with no model" do
    turn
    edit("old", "by hand\n")
    bundle.fire(:before_turn)
    expect(commits.last).to eq(source: "outside", files: ["old.md"], lines: { "Seen-by-session" => "test-session" })
  end

  it "says when the turn before never reached its end" do
    bundle.fire(:before_turn)
    edit("old", "by a turn that failed\n")
    bundle.fire(:before_turn)
    expect(commits.last[:lines]).to eq("Seen-by-session" => "test-session", "Turn-before" => "unfinished")
  end

  it "keeps a hand edit apart from the tool's change of the same file, and leaves other files to the turn" do
    turn do
      edit("old", "by hand\n")
      edit("other", "by a script\n")
      write("old", "by the model\n")
    end
    expect(commits.drop(1).map { |commit| [commit[:source], commit[:files]] })
      .to eq([["outside", %w[old.md]], ["tool", %w[index.md old.md]], ["turn", %w[other.md]]])
    expect(text_at("HEAD~2", "old.md")).to eq("by hand\n")
    expect(text_at("HEAD~1", "old.md")).to eq("by the model\n")
  end

  it "commits a removed memory with its overlays, and never its trash copy" do
    sandbox.write_memory("tips", "secret words\n")
    edit("tips.some-model", "secret overlay\n")
    sandbox.write_memory("tips.v2", "a memory of its own\n")
    start_session(bundle_dir).turn("drop it", answers: [
      { tool: "memory_write", args: { name: "tips", scope: "system", remove: true } }, "done"
    ])
    expect(Dir.glob(File.join(memories, ".bundles", ".trash", "*", "*")).map { |path| File.basename(path) })
      .to contain_exactly("tips.md", "tips.some-model.md")
    expect(commits.last).to include(source: "tool", files: %w[index.md tips.md tips.some-model.md])
    expect(git("log", "--all", "--name-only", "--format=")).not_to include(".trash")
  end

  it "drops a call whose end names another tool: the turn's commit has the change" do
    turn do
      bundle.tool_call({ name: "memory_write", path: "old", content: "x", scope: "system" })
      edit("old", "x\n")
      bundle.fire(:after_tool_call, tool: "read", status: "ok", call: { name: "read" }, result: "", output: "")
    end
    expect(sources).to eq(%w[start turn])
  end

  it "misses nothing when the plugin is reloaded in the middle of a call" do
    turn
    bundle.fire(:before_turn)
    bundle.tool_call({ name: "memory_write", path: "old", content: "x", scope: "system" })
    edit("old", "x\n")
    reloaded = load_bundle(bundle_dir)
    reloaded.fire(:after_tool_call, tool: "memory_write", status: "ok", call: { name: "memory_write" }, result: "", output: "")
    reloaded.fire(:after_turn, status: "completed")
    expect(commits.last).to include(source: "turn", files: ["old.md"])
  end

  it "takes the write tool's file under the memories, by any path to it" do
    projects = File.join(memories, "projects")
    FileUtils.mkdir_p(File.join(projects, "app-1234abcd"))
    File.symlink("app-1234abcd", File.join(projects, "app_old"))
    path = File.join(projects, "app_old", "plan.md")
    turn do
      tool("write", path: path, content: "x") { File.write(path, "x\n") }
      tool("write", path: File.join(sandbox.work_dir, "code.rb"), content: "x") { nil }
    end
    expect(commits.last).to include(source: "tool", files: ["projects/app-1234abcd/plan.md"])
    expect(commits.last[:lines]).to include("Tool" => "write")
    expect(commits.size).to eq(2)
  end

  # On a disk that folds case (macOS) git still calls the file N.md; on one
  # that doesn't (Linux), n.md is a new file.
  describe "after a rename that changes only the case" do
    let(:git_name) { File.exist?(File.join(memories, "N.md")) ? "N.md" : "n.md" }

    before do
      sandbox.write_memory("N", "one\n")
      turn
      File.rename(File.join(memories, "N.md"), File.join(memories, "n.md"))
    end

    def tool_commit = commits.find { |commit| commit[:source] == "tool" }

    it "commits the next write with who made it" do
      turn { write("n", "two\n") }
      expect(tool_commit).to include(files: [git_name, "index.md"].sort, lines: a_hash_including("Author" => "owner", "Tool-Id" => "t1"))
      expect(text_at("HEAD", git_name)).to eq("two\n")
    end

    it "commits its removal with who made it" do
      name = git_name # asked while the file is there
      turn do
        tool("memory_write", path: "n", scope: "system", remove: true) { FileUtils.rm(File.join(memories, "n.md")) }
      end
      expect(tool_commit).to include(files: [name], lines: a_hash_including("Author" => "owner"))
      expect(git("ls-tree", "--name-only", "HEAD").split).to eq(%w[index.md old.md])
    end
  end

  it "keeps two memories apart whose names differ only in case, where the disk does" do
    edit("N", "big\n")
    skip "this disk folds case" if File.exist?(File.join(memories, "n.md"))
    turn do
      edit("N", "by a script\n")
      write("n", "small\n")
    end
    expect(commits.drop(1).map { |commit| [commit[:source], commit[:files]] })
      .to eq([["tool", %w[index.md n.md]], ["turn", %w[N.md]]])
  end

  it "records names git would read as a pattern" do
    turn { write("w[x]*:y", "one\n") }
    expect(git("-c", "core.quotepath=off", "show", "--name-only", "--format=")).to include("w[x]*:y.md")
  end

  it "keeps out what is left out, and the bytes as they are" do
    File.write(File.join(memories, ".gitattributes"), "*.md text eol=crlf ident working-tree-encoding=UTF-16\n")
    File.write(File.join(memories, ".gitignore"), "private.md\n")
    edit("private", "ignored\n")
    edit("mine", "a\r\nb $Id$\n")
    File.write(File.join(memories, "x.tmp"), "half written")
    turn
    files = commits.first[:files]
    expect(files).to include("mine.md", ".gitignore")
    expect(files).not_to include("private.md", "x.tmp", ".index.lock")
    expect(text_at("HEAD", "mine.md")).to eq("a\r\nb $Id$\n")
  end

  it "goes on beside a folder that is a git repo" do
    turn
    FileUtils.mkdir_p(File.join(memories, "projects", "p"))
    system("git", "init", "-q", File.join(memories, "projects", "p"), exception: true)
    edit("old", "new text\n")
    turn
    expect(commits.last).to include(source: "outside", files: ["old.md"])
    expect(bundle.notices).to be_empty
  end

  describe "with a file it can't read" do
    def left_out = sandbox.log_records("memory_history_left_out").map { |record| record.fields["paths"] }

    it "records the other files with who made them, and says it once" do
      turn
      edit("locked", "x\n")
      lock_memory("locked")
      turn # nothing else changed
      turn { write("notes", "one\n") }
      expect(commits.drop(1)).to match([a_hash_including(source: "tool", files: %w[index.md notes.md],
                                                         lines: a_hash_including("Author" => "owner"))])
      expect(left_out).to eq(["locked.md"])
      expect(bundle.notices.map { |notice| [notice.text, notice.level] })
        .to eq([["the memory history leaves out locked.md: no right to read it", :warn]])
      expect(sandbox.log_records("memory_history_failed")).to be_empty
    end

    it "starts without it, and commits it once it can be read" do
      edit("locked", "x\n")
      lock_memory("locked")
      turn
      expect(commits.map { |commit| commit[:files] }).to eq([%w[index.md old.md]])
      File.chmod(0o600, File.join(memories, "locked.md"))
      turn
      expect(commits.last).to include(source: "outside", files: ["locked.md"])
    end

    it "keeps the text it has of one that was readable before" do
      sandbox.write_memory("locked", "kept\n")
      turn
      lock_memory("locked")
      turn { write("notes", "one\n") }
      expect(sources).to eq(%w[start tool])
      expect(text_at("HEAD", "locked.md")).to eq("kept\n")
    end

    it "commits a write beside an index.md that can't be read" do
      turn
      lock_memory("index")
      turn { tool("write", path: File.join(memories, "old.md"), content: "x") { edit("old", "x\n") } }
      expect(commits.last).to include(source: "tool", files: ["old.md"], lines: a_hash_including("Author" => "owner"))
      expect(left_out).to eq(["index.md"])
    end

    it "commits the rest when git finds it unreadable only as it takes it" do
      turn
      edit("old", "new text\n")
      edit("locked", "x\n")
      lock_memory("locked")
      File.chmod(0o600, File.join(memories, "locked.md"))
      real = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, "git") }.find { |file| File.executable?(file) }
      sandbox.fake_executable("git", <<~SH)
        case "$*" in *" add "*) chmod 000 "#{memories}/locked.md";; esac
        exec #{real} "$@"
      SH
      turn
      expect(commits.last).to include(source: "outside", files: include("old.md"))
      expect(bundle.notices.map(&:text)).to include(a_string_including("Permission denied"))
    end
  end

  it "follows a folder that becomes a link or a file, and a link that becomes a folder" do
    folder = File.join(memories, "projects", "p")
    FileUtils.mkdir_p(folder)
    File.write(File.join(folder, "a.md"), "a\n")
    turn
    File.rename(folder, "#{folder}2")
    File.symlink("p2", folder)
    turn
    expect(git("ls-tree", "-r", "--name-only", "HEAD", "projects").split).to eq(%w[projects/p projects/p2/a.md])
    FileUtils.rm(folder)
    FileUtils.mkdir_p(folder)
    File.write(File.join(folder, "b.md"), "b\n")
    turn
    expect(git("ls-tree", "-r", "--name-only", "HEAD", "projects").split).to eq(%w[projects/p/b.md projects/p2/a.md])
    FileUtils.rm_r(folder)
    File.write(folder, "a file\n")
    turn
    expect(git("ls-tree", "-r", "--name-only", "HEAD", "projects").split).to eq(%w[projects/p projects/p2/a.md])
    expect(bundle.notices).to be_empty
  end

  it "commits the rest when a new file is gone again before git takes it" do
    turn
    edit("old", "new text\n")
    edit("passing", "x\n")
    real = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, "git") }.find { |file| File.executable?(file) }
    sandbox.fake_executable("git", <<~SH)
      case "$*" in *" add "*) rm -f "#{memories}/passing.md";; esac
      exec #{real} "$@"
    SH
    turn
    expect(commits.last).to include(source: "outside", files: ["old.md"])
    expect(bundle.notices).to be_empty
  end

  it "reads none of the user's git settings" do
    File.write(ENV.fetch("GIT_CONFIG_GLOBAL"), <<~TEXT)
      [commit]
        gpgsign = true
      [user]
        signingkey = none
      [core]
        hooksPath = #{sandbox.bin_dir}
        excludesFile = #{sandbox.work_dir}/ignore
    TEXT
    FileUtils.mkdir_p([sandbox.bin_dir, sandbox.work_dir])
    File.write(File.join(sandbox.work_dir, "ignore"), "*.md\n")
    sandbox.fake_executable("pre-commit", "exit 1")
    turn { write("notes", "one\n") }
    expect(sources).to eq(%w[start tool])
    expect(git("log", "--format=%an %G?").lines.uniq).to eq(["chi memory-history N\n"])
  end

  it "doesn't touch the repo that git's own variables name (chi's specs under git rebase --exec)" do
    other = File.join(sandbox.work_dir, "other")
    system("git", "init", "-q", other, exception: true)
    git_dir = File.join(other, ".git")
    before = Dir.glob("**/*", File::FNM_DOTMATCH, base: git_dir).sort
    ENV.update("GIT_DIR" => git_dir, "GIT_WORK_TREE" => other, "GIT_INDEX_FILE" => File.join(git_dir, "index"),
               "GIT_AUTHOR_NAME" => "Someone", "GIT_GLOB_PATHSPECS" => "1")
    turn { write("notes", "one\n") }
    %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_AUTHOR_NAME GIT_GLOB_PATHSPECS].each { |name| ENV.delete(name) }
    expect(Dir.glob("**/*", File::FNM_DOTMATCH, base: git_dir).sort).to eq(before)
    expect(sources).to eq(%w[start tool])
    expect(git("log", "-1", "--format=%an")).to eq("chi memory-history\n")
  end

  describe "when it can't record" do
    def failures = sandbox.log_records("memory_history_failed").map { |record| record.fields["error"] }

    it "warns once and saves the memory when there is no git" do
      path = ENV.fetch("PATH")
      ENV["PATH"] = sandbox.bin_dir
      bundle.tool_call({ name: "memory_write", path: "notes", content: "one", scope: "system" })
      sandbox.write_memory("notes", "one\n")
      bundle.fire(:after_tool_call, tool: "memory_write", status: "ok", call: { name: "memory_write" }, result: "", output: "")
      ENV["PATH"] = path
      expect(File.read(File.join(memories, "notes.md"))).to eq("one\n")
      expect(bundle.notices.map { |notice| [notice.text, notice.level] })
        .to eq([["the memory history missed something: git not found. Your memories are saved as always.", :warn]])
      expect(failures).to eq(["git not found"])
    end

    it "warns once when its folder can't be written" do
      FileUtils.mkdir_p(data_dir)
      File.chmod(0o500, data_dir)
      write("notes", "one\n")
      expect(bundle.notices.map(&:text)).to contain_exactly(a_string_including("Permission denied"))
      expect(failures.size).to eq(1)
    ensure
      File.chmod(0o700, data_dir)
    end

    it "names a git that is too old" do
      sandbox.fake_executable("git", "echo git version 2.31.9")
      turn
      expect(failures).to eq(["git 2.31.9 is too old, it needs 2.32 or newer"])
    end

    it "commits nothing for another memories folder, and names both" do
      turn
      elsewhere = File.join(sandbox.work_dir, "config")
      FileUtils.mkdir_p(File.join(elsewhere, "samagotchi", "memories"))
      ENV["XDG_CONFIG_HOME"] = elsewhere
      load_bundle(bundle_dir).tap do |other|
        turn(plugin: other)
        expect(other.notices.map(&:text)).to contain_exactly(a_string_including(File.realpath(memories)).and(a_string_including(File.realpath(elsewhere))))
      end
      expect(sources).to eq(["start"])
    end

    it "skips a busy history without a warning; the next scan has the change" do
      turn
      File.open(File.join(data_dir, "history.lock")) do |lock|
        lock.flock(File::LOCK_EX)
        turn { edit("old", "while it was busy\n") }
      end
      expect(bundle.notices).to be_empty
      expect(sandbox.log_records("memory_history_busy").size).to eq(1)
      turn(plugin: load_bundle(bundle_dir))
      expect(commits.last).to include(source: "outside", files: ["old.md"])
    end

    it "stops a git that hangs, and the turn goes on" do
      turn
      stub_const("#{bundle.namespace}::Plugin::History::LIMIT", 0.3)
      sandbox.fake_executable("git", <<~SH)
        # chi asks git about the call's folder too: only the history's calls hang.
        case "$1" in --git-dir=*) echo $$ > "#{sandbox.work_dir}/pid"; exec sleep 60;; esac
      SH
      write("notes", "one\n")
      expect(failures).to eq(["git took too long"])
      expect(process_gone?(File.read(File.join(sandbox.work_dir, "pid")).to_i)).to be(true)
    end
  end

  describe "after a kill" do
    before { turn }

    it "works past the lock files a killed git left" do
      %w[index.lock HEAD.lock refs/heads/main.lock next-index-1.lock].each { |name| File.write(File.join(repo, name), "") }
      turn { write("notes", "one\n") }
      expect(sources).to eq(%w[start tool])
    end

    it "works after a git killed in the middle of a commit" do
      real = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, "git") }.find { |file| File.executable?(file) }
      fake = sandbox.fake_executable("git", <<~SH)
        case "$*" in *" commit "*) touch "#{repo}/index.lock"; kill -9 $$;; esac
        exec #{real} "$@"
      SH
      turn { write("notes", "one\n") }
      expect(bundle.notices.size).to eq(1)
      FileUtils.rm(fake)
      turn(plugin: load_bundle(bundle_dir))
      expect(commits.last).to include(source: "outside", files: %w[index.md notes.md])
      git("fsck", "--strict")
    end

    it "keeps the history locked until the git of a killed worker has ended" do
      real = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, "git") }.find { |file| File.executable?(file) }
      started = File.join(sandbox.work_dir, "started")
      sandbox.fake_executable("git", <<~SH)
        case "$*" in --git-dir=*" status "*) touch "#{started}"; sleep 0.6;; esac
        exec #{real} "$@"
      SH
      edit("old", "new text\n")
      worker = fork { bundle.fire(:before_turn) }
      wait_for("the worker's git") { File.exist?(started) }
      Process.kill("KILL", worker)
      Process.wait(worker)
      File.open(File.join(data_dir, "history.lock")) do |lock|
        expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be(false)
        wait_for("the lock") { lock.flock(File::LOCK_EX | File::LOCK_NB) }
      end
      turn
      expect(commits.last).to include(source: "outside", files: ["old.md"])
    end

    it "throws away a half-built repo, and finishes a swap" do
      FileUtils.rm_rf(repo)
      FileUtils.mkdir_p(File.join(data_dir, "history.git.new"))
      turn(plugin: load_bundle(bundle_dir))
      expect(sources).to eq(["start"])

      File.rename(repo, File.join(data_dir, "history.git.new"))
      FileUtils.mkdir_p(File.join(data_dir, "history.git.old"))
      turn(plugin: load_bundle(bundle_dir)) { write("notes", "one\n") }
      expect(Dir.children(data_dir).sort).to eq(%w[history.git history.lock])
      expect(sources.first).to eq("start")
    end
  end

  it "keeps two workers' writes apart, and loses none" do
    turn
    script = <<~RUBY
      require "samagotchi/testing"
      worker = ARGV[1]
      # The sandbox's folders come with the environment: the bundle must use them, not a sandbox of its own.
      kept = ENV.to_h
      bundle = Samagotchi::Testing::Bundle.load(ARGV[0], host: { session_id: worker })
      ENV.replace(kept)
      20.times do |n|
        name = "\#{worker}_\#{n}"
        call = { name: "memory_write", path: name, content: "x", scope: "system" }
        bundle.tool_call(call)
        bundle.sandbox.write_memory(name, "\#{worker} wrote \#{n}\\n")
        bundle.fire(:after_tool_call, tool: "memory_write", status: "ok", call: call, result: "", output: "", tool_id: "t\#{n}")
      end
      abort bundle.notices.map(&:text).join("\\n") if bundle.notices.any?
    RUBY
    load_path = $LOAD_PATH.flat_map { |dir| ["-I", dir] }
    pids = %w[a b].map { |worker| spawn(RbConfig.ruby, *load_path, "-e", script, bundle_dir, worker) }
    expect(pids.map { |pid| Process.wait2(pid).last.success? }).to eq([true, true])

    turn
    names = %w[a b].product((0...20).to_a).map { |worker, n| "#{worker}_#{n}" }
    expect(names.map { |name| text_at("HEAD", "#{name}.md") }).to eq(names.map { |name| "#{name[0]} wrote #{name[2..]}\n" })
    tools = commits.select { |commit| commit[:source] == "tool" }
    expect(tools.map { |commit| (commit[:files] - ["index.md"]).size }.uniq).to eq([1])
    tools.each { |commit| expect(commit[:files].first[0]).to eq(commit[:lines]["Session"]) }
    git("fsck", "--strict")
  end

  it "packs a repo with many loose objects after a worker's first turn, and stays whole" do
    turn
    stub_const("#{bundle.namespace}::Plugin::History::LOOSE_OBJECTS", 20)
    25.times { |n| write("fast", "version #{n}\n") }
    git("fsck", "--strict")
    other = load_bundle(bundle_dir)
    stub_const("#{other.namespace}::Plugin::History::LOOSE_OBJECTS", 20)
    turn(plugin: other)
    expect(git("count-objects").to_i).to eq(0)
    expect(git("rev-list", "--count", "HEAD")).to eq("26\n")
    expect(sandbox.log_records("memory_history_tidied").size).to eq(1)
    git("fsck", "--strict")
  end

  it "records whole turns: a memory_write, then a shell command, then an edit between turns" do
    session = start_session(bundle_dir)
    session.turn("save it", answers: [
      { tool: "memory_write", args: { name: "notes", content: "one\n", scope: "system" } },
      { tool: "execute", args: { command: "echo more >> #{File.join(memories, "notes.md")}" } }, "done"
    ])
    edit("notes", "by hand\n")
    session.turn("go on", answers: ["done"])

    expect(commits.drop(1).map { |commit| [commit[:source], commit[:files]] })
      .to eq([["tool", %w[index.md notes.md]], ["turn", %w[notes.md]], ["outside", %w[notes.md]]])
    expect(commits[1][:lines]).to include("Tool" => "memory_write", "Tool-Id" => a_string_matching(/\At\d+\z/), "Author" => "owner")
    expect(session.notices.map(&:text)).to be_empty
  end
end
