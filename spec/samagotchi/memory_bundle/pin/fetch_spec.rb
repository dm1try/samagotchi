# frozen_string_literal: true

require "spec_helper"
require_relative "../../../support/fake_executables"
require "digest"
require "open3"
require "samagotchi/memory_bundle/pin/fetch"
require "tmpdir"

RSpec.describe Samagotchi::MemoryBundle::Pin::Fetch do
  let(:error) { Samagotchi::MemoryBundle::Pin::Error }
  let(:files) { Samagotchi::MemoryBundle::Pin::Files }
  let(:url) { "file://#{git_repo}" }
  let(:tmp) { Dir.mktmpdir("pin-fetch") }
  # What a git that changes files would change: line ends, $Id$.
  let(:note) { "one\r\ntwo\n$Id$\n" }

  # Where the code under test makes its temp folders, looked at after each example.
  around do |example|
    Dir.mktmpdir("pin-temp") do |dir|
      @temp = dir
      with_env("TMPDIR" => dir) { example.run }
    end
  end

  before { release("v0.2.1") }

  after do
    FileUtils.remove_entry(tmp)
    expect(Dir.children(@temp).grep(/\Achi-pin-/)).to eq([])
  end

  def git(*)
    system("git", "-C", git_repo, "-c", "user.name=x", "-c", "user.email=x@example.invalid", "-c", "core.autocrlf=false",
           "-c", "protocol.file.allow=always", *, out: File::NULL, err: File::NULL, exception: true)
  end

  def write(path, text)
    file = File.join(git_repo, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, text)
  end

  def manifest(version: "0.2.1", name: "nah", sha: Digest::SHA256.hexdigest(note))
    "name: #{name}\nversion: #{version}\nfiles:\n  note.md: sha256:#{sha}\n"
  end

  def commit(tag, *options)
    git("add", "-A")
    git("commit", "-q", "--allow-empty", "-m", "x")
    git("tag", "-f", *options, tag)
  end

  def release(tag, *options, **manifest_options)
    write("manifest.yml", manifest(version: tag.delete_prefix("v"), **manifest_options))
    write("note.md", note)
    write("README.md", "a repo\n")
    write("spec/nah_spec.rb", "")
    commit(tag, *options)
  end

  # The repo's files without .git.
  def git_repo_copy
    File.join(tmp, "copy").tap do |dir|
      FileUtils.cp_r(git_repo, dir)
      FileUtils.rm_rf(File.join(dir, ".git"))
    end
  end

  def head = IO.popen(["git", "-C", git_repo, "rev-parse", "HEAD"], &:read).strip

  def resolve(tag: "v0.2.1", name: "nah", repo: url) = described_class.resolve(name: name, repo: repo, tag: tag)

  # Each file the block gets, with its bytes.
  def fetched(pin)
    described_class.call(pin) do |dir, _left_out|
      Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).select { |path| File.file?(File.join(dir, path)) }
         .to_h { |path| [path, File.binread(File.join(dir, path))] }
    end
  end

  # Both ways refuse, in the same words.
  def expect_refused(words, pin: nil, **)
    expect { resolve(**) }.to raise_error(error, words)
    return unless pin

    expect { described_class.call(pin) { raise "yielded" } }.to raise_error(error, words)
  end

  it "makes a pin of a tag, and gets exactly the bundle's files by it" do
    pin = resolve
    expect(pin.to_h).to match("name" => "nah", "repo" => url, "tag" => "v0.2.1", "commit" => head, "digest" => files.digest(git_repo_copy))
    expect(fetched(pin)).to eq("manifest.yml" => manifest, "note.md" => note, "spec/nah_spec.rb" => "")

    seen = nil
    answer = described_class.call(pin) do |dir, left_out|
      seen = dir
      expect(File.basename(dir)).to eq("nah")
      expect(left_out).to eq(["README.md"])
      expect(files.digest(dir)).to eq(pin.digest)
      :answer
    end
    expect(answer).to eq(:answer)
    expect(File.exist?(seen)).to be(false)
  end

  it "lets the block's own error through and removes the folder" do
    expect { described_class.call(resolve) { raise KeyError, "mine" } }.to raise_error(KeyError, "mine")
  end

  it "takes the commit of an annotated tag, not the tag object" do
    release("v0.2.2", "-a", "-m", "x")
    pin = resolve(tag: "v0.2.2")
    expect(pin.commit).to eq(head)
    expect(fetched(pin)).to include("note.md" => note)
  end

  it "takes the tag when a branch has its name" do
    tagged = head
    git("checkout", "-q", "-b", "v0.2.1")
    write("note.md", "the branch\n")
    git("commit", "-q", "-a", "-m", "x")
    pin = resolve
    expect(pin.commit).to eq(tagged)
    expect(fetched(pin)).to include("note.md" => note)
  end

  it "refuses a moved tag, also when the files are the same, and before it looks at them" do
    pin = resolve
    old = pin.commit
    commit("v0.2.1")
    words = "nah v0.2.1 from #{url}: the tag points at commit #{head}, the pin says #{old}: the tag was moved. " \
            "Don't use it: ask for a new version under a new tag, and pin that"
    expect { fetched(pin) }.to raise_error(error, words)

    release("v0.2.1", name: "other")
    expect { fetched(pin) }.to raise_error(error, /the tag was moved/)
  end

  it "refuses the right commit with another digest" do
    pin = resolve
    other = "sha256:#{"0" * 64}"
    expect { fetched(pin.with(digest: other)) }.to raise_error(error, /the files' digest is #{pin.digest}, the pin says #{other}: /)
  end

  it "refuses another bundle's name, and a version that isn't the tag's" do
    expect_refused(/names the bundle "nah", the pin says "other"/, name: "other", pin: resolve.with(name: "other"))
    git("tag", "v0.3.0")
    expect_refused(/its manifest says version 0.2.1, the tag says 0.3.0/, tag: "v0.3.0", pin: resolve.with(tag: "v0.3.0"))
  end

  it "refuses a stale sha, and a file the manifest names that isn't there" do
    release("v0.2.2", sha: "0" * 64)
    expect_refused(/a wrong or no sha256 for note.md: /, tag: "v0.2.2")
    git("rm", "-q", "note.md")
    commit("v0.2.3")
    write("manifest.yml", manifest(version: "0.2.3"))
    commit("v0.2.3")
    expect_refused(/names note.md, which isn't there/, tag: "v0.2.3")
  end

  it "refuses a link and a submodule, and looks at them before the manifest" do
    File.symlink("/etc/passwd", File.join(git_repo, "more.md"))
    File.delete(File.join(git_repo, "manifest.yml"))
    commit("v0.2.2")
    # The user's git writes links as plain files; the check still sees one.
    config("[core]\n\tsymlinks = false\n") { expect_refused(/more.md is a symlink/, tag: "v0.2.2") }

    git("rm", "-q", "more.md")
    git("update-index", "--add", "--cacheinfo", "160000,#{head},vendor/sub")
    git("commit", "-q", "-m", "x")
    git("tag", "v0.2.3")
    expect_refused(%r{"vendor/sub" is a submodule}, tag: "v0.2.3")
  end

  # A tag on a commit whose tree holds +entries+ as they are, [mode, name, id]
  # each: git add would never write two entries that fall on one file.
  def tag_tree(tag, entries)
    raw = entries.map { |mode, name, id| "#{mode} #{name}\0".b + [id].pack("H*") }.join
    tree = piped(raw, "hash-object", "-t", "tree", "-w", "--stdin", "--literally")
    git("tag", tag, piped("", "commit-tree", tree, "-m", "x"))
  end

  def piped(input, *)
    out, status = Open3.capture2("git", "-C", git_repo, "-c", "user.name=x", "-c", "user.email=x@example.invalid", *, stdin_data: input, binmode: true)
    raise "git failed" unless status.success?

    out.strip
  end

  it "refuses two paths that a checkout would put in one place, before the checkout" do
    write("manifest.yml", manifest(version: "0.2.2"))
    text = piped(manifest(version: "0.2.2"), "hash-object", "-w", "--stdin")
    data = piped(note, "hash-object", "-w", "--stdin")
    folder = lambda do |name|
      piped("100644 #{name}\0".b + [data].pack("H*"), "hash-object", "-t", "tree", "-w", "--stdin", "--literally")
    end
    base = [["100644", "manifest.yml", text], ["100644", "note.md", data]]
    cases = {
      "v0.2.2" => [[["120000", "foo", data], ["100644", "foo", data]], %w[foo foo]],
      "v0.2.3" => [[["100644", "Foo", data], ["100644", "foo", data]], %w[Foo foo]],
      "v0.2.4" => [[["40000", "A", folder.call("x")], ["40000", "a", folder.call("y")]], %w[A/x a/y]],
      "v0.2.5" => [[["100644", "b", data], ["40000", "B", folder.call("y")]], %w[b B/y]]
    }
    cases.each do |tag, (more, (one, other))|
      tag_tree(tag, base + more)
      expect_refused(/"#{one}" and "#{other}" are one place on some disks/, tag: tag)
    end
    # The Kelvin sign is a k on a Mac's disk: which file came out would not show.
    tag_tree("v0.2.6", base + [["100644", "k", data], ["100644", "\u212A", data]])
    expect_refused(/paths are plain ASCII/, tag: "v0.2.6")
  end

  it "reads no file outside the folder for a name in the manifest" do
    outside = File.join(tmp, "outside")
    File.write(outside, "secret")
    sha = Digest::SHA256.hexdigest("secret")
    up = "#{"../" * 20}#{outside.delete_prefix("/")}"
    write("scripts/run", "")
    lines = "files:\n  note.md: sha256:#{Digest::SHA256.hexdigest(note)}\n"
    {
      "v0.2.2" => "#{lines}  #{up}: sha256:#{sha}\n",
      # YAML keeps the last of two equal keys; the sha lines are read as text.
      "v0.2.3" => "files:\n  #{up}: sha256:#{sha}\n#{lines}",
      "v0.2.4" => "scripts:\n  #{up}: sha256:#{sha}\nscripts: {}\n#{lines}"
    }.each do |tag, text|
      write("manifest.yml", "name: nah\nversion: #{tag.delete_prefix("v")}\n#{text}")
      commit(tag)
      expect_refused(/manifest.yml names .*outside, which isn't there/, tag: tag)
    end
  end

  it "checks a pin that was not read from a hash" do
    pin = resolve
    { name: "../../victim", repo: "ext::sh", tag: "main", commit: "x", digest: nil }.each do |field, value|
      expect { fetched(pin.with(field => value)) }.to raise_error(error, /\Athe pin('s| has no) #{field}/)
    end
  end

  it "refuses a missing tag, a tag with no manifest or an unreadable one, and a repo it can't reach" do
    expect_refused(/\Anah v0.9.0 from #{url}: git fetch failed: .*v0\.9\.0/m, tag: "v0.9.0", pin: resolve.with(tag: "v0.9.0"))
    expect_refused(/git fetch failed: /, repo: "#{url}-nowhere", pin: resolve.with(repo: "#{url}-nowhere"))
    write("manifest.yml", "name: [\n")
    commit("v0.2.2")
    expect_refused(/manifest.yml is not valid YAML/, tag: "v0.2.2")
    git("rm", "-q", "manifest.yml")
    commit("v0.2.3")
    expect_refused(/manifest.yml not found/, tag: "v0.2.3")
  end

  it "refuses a manifest that only the sha check can't read" do
    write("manifest.yml", "#{manifest(version: "0.2.2")}description: :symbol\n")
    commit("v0.2.2")
    expect_refused(/\Anah v0.2.2 from .*Symbol/, tag: "v0.2.2")
  end

  it "checks what it is given before it asks the repo" do
    expect { resolve(repo: "git@example.invalid:x/nah") }.to raise_error(error, /the pin's repo/)
    expect { resolve(tag: "main") }.to raise_error(error, /the pin's tag/)
  end

  it "says so when git isn't there" do
    with_env("PATH" => tmp) { expect { resolve }.to raise_error(error, /git can't be run/) }
  end

  # @param text [String] the user's ~/.gitconfig during the block
  def config(text, &)
    path = File.join(tmp, "gitconfig")
    File.write(path, text)
    with_env("GIT_CONFIG_GLOBAL" => path, &)
  end

  it "gives the bytes as committed, whatever the user's git config and the repo's .gitattributes say, and runs no hook" do
    write(".gitattributes", "*.md text eol=crlf ident filter=loud working-tree-encoding=UTF-16\n")
    # As .gitattributes would be read when adding: the bytes go in untouched.
    write(".git/info/attributes", "* -text -eol -ident -filter -working-tree-encoding\n")
    commit("v0.2.1")
    ran = File.join(tmp, "ran")
    hook = "#!/bin/sh\necho ran >> '#{ran}'\n"
    %w[template/hooks hooks].each do |dir|
      FileUtils.mkdir_p(File.join(tmp, dir))
      %w[post-checkout reference-transaction fsmonitor].each { |name| FakeExecutables.fake_executable(File.join(tmp, dir), name, hook) }
    end
    # A template's own config would be the checkout's.
    File.write(File.join(tmp, "template/config"), "[url \"file:///nowhere/\"]\n\tinsteadOf = file://\n")
    pin = resolve
    ["", "[core]\n\thooksPath = #{tmp}/hooks\n"].each do |hooks|
      config(<<~CONFIG) { expect([resolve, fetched(pin)["note.md"]]).to eq([pin, note]) }
        [init]
        \ttemplateDir = #{tmp}/template
        \tdefaultObjectFormat = sha256
        [core]
        \tautocrlf = true
        \tsymlinks = false
        \tfsmonitor = #{tmp}/hooks/fsmonitor
        [filter "loud"]
        \tsmudge = tr a-z A-Z
        \trequired = true
        #{hooks}
      CONFIG
    end
    expect(File.exist?(ran)).to be(false)
  end
end
