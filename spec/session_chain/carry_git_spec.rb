# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "spec_helper"
require "samagotchi/session_chain/carry_git"

# What git says of the files a continued session changed.
RSpec.describe Samagotchi::SessionChain::CarryGit do
  let(:tmp) { File.realpath(Dir.mktmpdir("carry-git")) }
  let(:repo) { File.join(tmp, "app") }

  after { FileUtils.rm_rf(tmp) }

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=s", "-c", "user.email=s@example.com", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  def file(dir, name, text = "one\n")
    path = File.join(dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  before do
    FileUtils.mkdir_p(repo)
    git(tmp, "init", "-q", "-b", "main", repo)
    file(repo, ".gitignore", "tmp/\n")
    %w[lib/clean.rb lib/changed.rb lib/deleted.rb].each { |name| file(repo, name) }
    git(repo, "add", ".")
    git(repo, "commit", "-q", "-m", "first")
  end

  def states(*paths, **) = described_class.new(**).states(paths).transform_values(&:state)

  it "tells committed, changed, staged, new, ignored, deleted and gone files apart, each under its branch" do
    file(repo, "lib/changed.rb", "two\n")
    File.delete(File.join(repo, "lib/deleted.rb"))
    file(repo, "lib/новый файл.rb")
    file(repo, "lib/staged.rb")
    git(repo, "add", "lib/staged.rb")
    file(repo, "tmp/out.txt")
    paths = ["lib/clean.rb", "lib/changed.rb", "lib/deleted.rb", "lib/новый файл.rb", "lib/staged.rb", "tmp/out.txt", "lib/never.rb"]
            .map { |name| File.join(repo, name) }

    found = described_class.new.states(paths)

    expect(found.values.map(&:state)).to eq(%i[clean changed deleted new changed ignored gone])
    expect(found.values.first(6)).to all(have_attributes(root: repo, branch: "main"))
    expect(found[paths[3]].shown).to eq("lib/новый файл.rb")
  end

  it "asks each work tree on its own, and reads a path through a link" do
    tree = File.join(tmp, "app-fix")
    git(repo, "worktree", "add", "-q", "-b", "fix/login", tree)
    File.symlink(tree, File.join(tmp, "link"))
    here = file(repo, "a.rb")
    there = file(tree, "b.rb")
    linked = File.join(tmp, "link", "b.rb")

    found = described_class.new.states([here, there, linked])

    expect(found[here]).to have_attributes(root: repo, branch: "main", state: :new)
    expect(found[there]).to have_attributes(root: tree, branch: "fix/login", state: :new)
    expect(found[linked]).to have_attributes(root: tree, shown: "b.rb", state: :new)
  end

  it "names the folder that is gone, in a repository or outside one" do
    tree = File.join(tmp, "app-old")
    inside = File.join(repo, ".trees", "x", "lib", "a.rb")
    found = described_class.new.states([File.join(tree, "lib", "a.rb"), inside])

    expect(found.values.map(&:state)).to eq(%i[folder_gone folder_gone])
    expect(found.values.map(&:root)).to eq([tree, File.join(repo, ".trees")])
  end

  it "says so for a file in no repository" do
    expect(states(file(tmp, "notes.md"), File.join(tmp, "nothing.md")).values).to eq(%i[no_git gone])
  end

  it "takes a name with pathspec signs as it is" do
    expect(states(file(repo, ":(top)*.rb")).values).to eq([:new])
  end

  it "gives up on a git that hangs, stops it, and asks no more once the time is up" do
    other = File.join(tmp, "other")
    git(tmp, "init", "-q", other)
    script = file(tmp, "bin/git", "#!/bin/sh\necho x >> #{tmp}/calls\nsleep 30\n")
    File.chmod(0o755, script)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    found = states(file(repo, "a.rb"), file(other, "b.rb"), command: [script], each_sec: 1, all_sec: 1)

    expect(found.values).to eq(%i[unknown unknown])
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 4
    expect(File.readlines(File.join(tmp, "calls")).size).to eq(1)
  end

  it "leaves the files unknown when git fails or is not there" do
    path = file(repo, "a.rb")

    expect(states(path, command: ["/nonexistent/git"]).values).to eq([:unknown])
    expect(states(path, command: ["false"]).values).to eq([:unknown])
  end

  it "stays within the time a continue gives it" do
    expect(described_class::ALL_SEC).to be < 2
    expect(described_class::EACH_SEC).to be <= 1
    expect(described_class::COMMAND).to include("--no-optional-locks")
  end
end
