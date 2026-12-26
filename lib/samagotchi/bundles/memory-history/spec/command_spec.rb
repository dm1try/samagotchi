# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "open3"

# /memory-history on a history made with real git: what it prints, and what
# is left in the repo after a forget.
RSpec.describe "The memory-history bundle's command", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:memories) { sandbox.memory_dir }
  let(:data_dir) { sandbox.data_dir("memory-history") }
  let(:repo) { File.join(data_dir, "history.git") }

  around(:each, :in_work_dir) { |example| Dir.chdir(sandbox.work_dir) { example.run } }

  def git(*args)
    out, status = Open3.capture2e("git", "--git-dir=#{repo}", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  def run(line, **) = bundle.command("/memory-history #{line}", **)

  # A memory's text, committed as a turn that wrote it.
  def save(name, text, scope: "system")
    call = { name: "memory_write", path: name, content: text, scope: scope }
    bundle.fire(:before_turn)
    bundle.tool_call(call)
    sandbox.write_memory(name, text, scope: scope, description: "about #{name}")
    bundle.fire(:after_tool_call, tool: "memory_write", status: "ok", call: call, result: "", output: "", tool_id: "t1")
    bundle.fire(:after_turn, status: "completed")
  end

  # Every object of the repo, reachable or not, as one text.
  def objects
    ids = git("cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)").lines.map(&:split)
    ids.map { |id, type| type == "tree" ? "" : git("cat-file", type, id) }.join("\n")
  end

  it "says that there is nothing yet, and makes nothing" do
    memories
    expect(run("")).to eq("no history yet: it starts with the next turn")
    expect(File.exist?(repo)).to be(false)
  end

  it "shows its usage for a line it can't read" do
    save("notes", "one\n")
    ["what", "diff", "log a b", "log 0", "export 7d", "forget", "forget a --all", "log --since", "diff notes x"].each do |line|
      expect(run(line)).to start_with("usage:"), line
    end
    expect(run("log --verbose")).to start_with("no option --verbose\nusage:")
    expect(run("log --scope team")).to eq("--scope is project or system")
    expect(run("log 'a")).to start_with("Unmatched quote")
    expect(run("log --since soon")).to start_with("soon is no time\nusage:")
    expect(run("log ../x")).to eq("../x is no memory name")
    expect(run("log nothing")).to eq("the history has no memory nothing")
  end

  it "status counts the commits and what waits" do
    save("notes", "one\n")
    save("notes", "two\n")
    expect(run("status").lines.last).to eq("not committed yet: 0 files")
    File.write(File.join(memories, "notes.md"), "by hand\n")
    lines = run("").lines(chomp: true)
    expect(lines[0]).to start_with("history: #{repo} (").and end_with(" MB)")
    expect(lines[1]).to eq("of: #{File.realpath(memories)}")
    expect(lines[2]).to match(/\Acommits: 2, from \d{4}-\S+ \S+ to \d{4}-\S+ \S+\z/)
    expect(lines[3]).to eq("not committed yet: 1 file (the next turn commits them)")
  end

  it "log names the time, the source, the model and the files, newest first" do
    sandbox.write_memory("old", "from before\n")
    save("notes", "one\n")
    save("notes", "two words\n")
    rows = run("log").lines(chomp: true)
    expect(rows.size).to eq(3)
    expect(rows.first).to match(/\A\d{4}-\d\d-\d\d \d\d:\d\d · \h{7,} · tool memory_write · test:model · session test-ses · index.md, notes.md\z/)
    expect(rows.last).to match(/ · start · session test-ses · index.md, old.md\z/)
    expect(run("log 1").lines(chomp: true)).to eq([rows.first, "the newest 1: /memory-history log N shows more"])
    expect(run("log old").lines.size).to eq(1)
    expect(run("log notes.md --scope system 1 --since 1h").lines.first).to end_with("· notes.md\n")
    expect(run("log --since 2090-01-01")).to eq("no commits since 2090-01-01 00:00")
    expect(run("log notes --scope project")).to eq("the history has no memory notes in the project scope")
  end

  it "diff shows the memory now against an older text" do
    save("notes", "one\nsame\n")
    expect(run("diff notes")).to eq("notes (system) has no older version yet")
    save("notes", "two\nsame\n")
    save("notes", "three\nsame\n")
    expect(run("diff notes")).to match(/\A--- notes \(\S+ \S+\)\n\+\+\+ notes \(now\)\n@@ -1,2 \+1,2 @@\n-two\n\+three\n same\z/)
    expect(run("diff notes 2")).to include("-one\n+three")
    expect(run("diff notes 3")).to eq("notes (system) has 2 older versions")
    File.write(File.join(memories, "notes.md"), "by hand\nsame\n")
    expect(run("diff notes")).to include("-three\n+by hand")
    FileUtils.rm(File.join(memories, "notes.md"))
    expect(run("diff notes")).to include("+++ notes (removed)").and include("-three\n-same")
  end

  # In the session's folder, as a worker is: memory_write's project is the process's.
  it "follows a project's folder to its new name", :in_work_dir do
    folder = sandbox.memory_dir("project")
    save("plan", "one\n", scope: "project")
    renamed = File.join(File.dirname(folder), "shop-1a2b3c4d")
    File.rename(folder, renamed)
    File.symlink(File.basename(renamed), folder)
    save("plan", "two\n", scope: "project")
    expect(run("log plan").lines.map { |row| row.split(" · ")[2] }).to eq(["tool memory_write", "outside", "tool memory_write"])
    expect(run("diff plan")).to include("-one\n+two")
    run("forget plan --yes", user_typed: true)
    expect(objects).not_to match(/^one$/)
  end

  describe "export" do
    let(:target) { File.join(sandbox.work_dir, "home", "samagotchi", "memories") }

    # Commits with their own times, as old ones have.
    def save_at(time, name, text)
      File.write(File.join(memories, "#{name}.md"), text)
      system({ "GIT_COMMITTER_DATE" => time, "GIT_AUTHOR_DATE" => time }, "git", "--git-dir=#{repo}", "--work-tree=#{memories}",
             "commit", "-qam", "x", chdir: memories, exception: true)
    end

    it "writes the files as they were, byte for byte" do
      File.binwrite(File.join(memories, "bytes.md"), "a\r\n$Id$\xFF\n")
      File.write(File.join(memories, ".gitattributes"), "*.md text eol=crlf ident export-ignore\n")
      save("notes", "one\n")
      save_at("2090-01-01T10:00:00", "notes", "two\n")
      save_at("2090-01-02T10:00:00", "notes", "three\n")

      expect(run("export 2090-01-01 #{target}")).to start_with("#{target} has the memories as they were in commit")
        .and include("made 2090-01-01 10:00", "config.yml")
      expect(File.read(File.join(target, "notes.md"))).to eq("two\n")
      expect(File.binread(File.join(target, "bytes.md"))).to eq("a\r\n$Id$\xFF\n".b)
      expect(Dir.children(target).sort).to eq(%w[.gitattributes bytes.md index.md notes.md])

      run("export 2090-01-02T09:59 '#{target}2'")
      expect(File.read(File.join("#{target}2", "notes.md"))).to eq("two\n")
      run("export #{git("rev-parse", "--short", "HEAD").strip} #{target}3")
      expect(File.read(File.join("#{target}3", "notes.md"))).to eq("three\n")
      expect(git("log", "-1", "--format=%s")).to eq("x\n")
      expect(Dir.children(repo)).not_to include("export.index")
    end

    it "refuses a folder that is there, one in the memories, and a time before the history" do
      save("notes", "one\n")
      FileUtils.mkdir_p(target)
      expect(run("export 1h #{target}")).to end_with("is there already: name a new folder")
      expect(run("export 1h #{memories}/copy")).to end_with("is in the memories folder: name one outside it")
      expect(run("export 7d #{target}2")).to start_with("the history starts later than 7d")
      expect(run("export abcdef12 #{target}2")).to eq("no commit abcdef12")
      expect(Dir.exist?("#{target}2")).to be(false)
    end
  end

  describe "forget" do
    before do
      save("other", "stays 1\n")
      save("notes", "password one\n")
      save("notes", "password two\n")
      save("other", "stays 2\n")
      save("notes", "clean today\n")
    end

    it "says what it would do, and changes nothing" do
      before = git("rev-parse", "HEAD")
      text = run("forget notes")
      expect(text).to start_with("This takes notes (system) out of the history. 3 commits changed it:\n  notes.md\nToday's version stays")
      expect(text).to include("chi bundle trash", "in old versions of index.md").and end_with("/memory-history forget notes --scope system --yes")
      expect(run("forget notes --yes")).to start_with("only you can do this")
      expect(run("forget --all")).to end_with("/memory-history forget --all --yes")
      expect(run("forget --all --yes")).to start_with("only you can do this")
      expect(git("rev-parse", "HEAD")).to eq(before)
    end

    it "takes the old text out of every object, keeps today's file and the others' history" do
      File.write(File.join(memories, "other.md"), "not committed yet\n")
      expect(run("forget notes --yes", user_typed: true))
        .to eq("notes (system) is forgotten: its old versions are gone from the history. " \
               "Today's version stays, as the first one of a new history.")

      expect(objects).not_to include("password")
      expect(objects).to include("clean today", "stays 1", "stays 2")
      expect(Dir.children(data_dir).sort).to eq(%w[history.git history.lock])
      expect(File.read(File.join(memories, "notes.md"))).to eq("clean today\n")
      expect(git("log", "--format=%s", "--", "notes.md")).to eq("forget: notes.md\n")
      expect(git("log", "--format=%s", "--", "other.md").lines.size).to eq(2)
      expect(git("log", "-1", "--format=%b", "--", "other.md")).to include("Source: tool", "Tool: memory_write")
      git("fsck", "--strict")

      save("notes", "tomorrow\n")
      expect(run("log notes").lines.map { |row| row.split(" · ")[2] }).to eq(["tool memory_write", "forget"])
      expect(git("log", "--format=%b", "--", "other.md")).to include("Source: outside")
    end

    it "takes names git would read as a pattern as they are" do
      save("n[o]*tes: é", "password three\n")
      save("n[o]*tes: é", "clean\n")
      save("ñ [x]", "stays 3\n")
      save("ñ [x]", "stays 4\n")
      expect(run("forget 'n[o]*tes: é' --yes", user_typed: true)).to include("is forgotten")
      expect(objects).to include("password two", "stays 3").and(satisfy { |text| !text.include?("password three") })
      expect(run("log 'ñ [x]'").lines.size).to eq(2)
    end

    it "keeps nothing of a memory that is gone" do
      FileUtils.rm(File.join(memories, "notes.md"))
      expect(run("forget notes")).to include("Nothing of it is a memory today, so nothing of it stays.")
      run("forget notes --yes", user_typed: true)
      expect(objects).not_to match(/password|clean today/)
      expect(run("log notes")).to eq("the history has no memory notes")
    end

    it "takes a memory's overlays along, and not a dotted name that is a memory" do
      File.write(File.join(memories, "notes.test-model.md"), "password overlay\n")
      save("notes.v2", "a memory of its own\n")
      save("notes.v2", "changed\n")
      FileUtils.rm(File.join(memories, "notes.v2.md"))
      File.write(File.join(memories, "index.md"), "no lines any more\n")
      bundle.fire(:before_turn)
      expect(run("forget notes")).to include(":\n  notes.md\n  notes.test-model.md\n").or include(":\n  notes.test-model.md\n  notes.md\n")
      expect(run("diff notes.v2")).to include("+++ notes.v2 (removed)")
      run("forget notes --yes", user_typed: true)
      expect(objects).to include("a memory of its own")
      expect(git("log", "--format=%s", "--", "notes.test-model.md")).to eq("forget: notes.md and 1 more\n")
      expect(objects).not_to include("password one")
    end

    it "works when the history holds nothing else" do
      FileUtils.rm_rf(data_dir)
      FileUtils.rm(Dir.glob(File.join(memories, "*.md")) - [File.join(memories, "notes.md")])
      bundle.fire(:before_turn)
      FileUtils.rm(File.join(memories, "notes.md"))
      run("forget notes --yes", user_typed: true)
      expect(objects).not_to include("clean today")
      save("notes", "a new start\n")
      expect(run("log notes").lines.size).to eq(1)
    end

    it "keeps the old history when it can't make the new one" do
      before = git("rev-parse", "HEAD")
      real = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, "git") }.find { |file| File.executable?(file) }
      sandbox.fake_executable("git", <<~SH)
        case "$*" in *" fast-export "*) #{real} "$@" | head -c 600; exit 1;; esac
        exec #{real} "$@"
      SH
      expect { run("forget notes --yes", user_typed: true) }.to raise_error(Samagotchi::Plugin::CommandError, /fast-/)
      expect(git("rev-parse", "HEAD")).to eq(before)
    end

    it "--all deletes the history, and the next turn starts one" do
      expect(run("forget --all --yes", user_typed: true)).to eq("The history is deleted. The next turn starts a new one.")
      expect(Dir.children(data_dir)).to eq(["history.lock"])
      expect(run("forget --all --yes", user_typed: true)).to eq("no history yet")
      bundle.fire(:before_turn)
      expect(git("log", "--format=%s")).to eq("start: 3 files\n")
    end
  end
end
