# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../../script/release/release_tools"

# bundles.lock.yml and the copies it names: `rake bundles:pull`, and what
# `rake bundles:check` and `bundles:sha` do with a copy.
RSpec.describe BundleLock do
  let(:tmp) { Dir.mktmpdir("bundle-lock-") }
  let(:root) { File.join(tmp, "chi") }
  let(:repo) { File.join(tmp, "nah-repo") }
  let(:url) { "file://#{repo}" }
  let(:folder) { File.join(root, "lib/samagotchi/bundles/nah") }
  let(:lock) { File.join(root, "bundles.lock.yml") }
  let(:way_out) { "(it is a copy: change it in #{url}, tag it, then rake 'bundles:pull[nah,vX.Y.Z]')" }

  before do
    write(root, ".gitignore", "tmp/\nmemories/\n")
    write_bundle(root, "lib/samagotchi/bundles/nah/", version: "0.1.0", note: "first")
    write(folder, "old.txt", "goes away")
    write_bundle(root, "lib/samagotchi/bundles/own/", version: "0.1.0", note: "ours", name: "own")
    commit(root)
    release("0.2.0", note: "second")
  end

  after { FileUtils.rm_rf(tmp) }

  def git(dir, *)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=x", "-c", "user.email=x@example.invalid",
                                  "-c", "core.autocrlf=false", *)
    raise out unless status.success?

    out
  end

  def commit(dir)
    git(dir, "init", "-q") unless Dir.exist?(File.join(dir, ".git"))
    git(dir, "add", "-A")
    git(dir, "commit", "-q", "--allow-empty", "-m", "x")
  end

  def write(dir, path, text)
    file = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, text)
  end

  def write_bundle(dir, below, version:, note:, name: "nah", extra: "")
    write(dir, "#{below}note.md", note)
    write(dir, "#{below}manifest.yml",
          "name: #{name}\nversion: #{version}\n#{extra}files:\n  note.md: sha256:#{Digest::SHA256.hexdigest(note)}\n")
  end

  # A version of the bundle in its own repo, with +files+ beside it.
  def release(version, note:, files: {}, extra: "")
    write_bundle(repo, "", version: version, note: note, extra: extra)
    { "LICENSE" => "free", "README.md" => "a repo", "spec/nah_spec.rb" => "" }.merge(files).each { |path, text| write(repo, path, text) }
    commit(repo)
    git(repo, "tag", "-f", "v#{version}")
  end

  def pull(tag, repo: nil) = described_class.pull!(root, "nah", tag, repo: repo)

  def first_pull
    pull("v0.2.0", repo: url).tap { commit(root) }
  end

  def files = Dir.glob("**/*", File::FNM_DOTMATCH, base: folder).select { |path| File.file?(File.join(folder, path)) }.sort

  def problems = described_class.problems(root)

  # The pull says +words+ and leaves the folder, the lock and tmp/ as they were.
  def expect_refused(words, tag, **)
    before = state
    expect { pull(tag, **) }.to raise_error(StandardError, words) { |e|
      expect([described_class::Error, described_class::Pin::Error]).to include(e.class)
    }
    expect(state).to eq(before)
  end

  def state
    [files.to_h { |path| [path, File.binread(File.join(folder, path))] }, File.exist?(lock) && File.read(lock),
     Dir.glob(File.join(root, "tmp/*"))]
  end

  it "every copy in this repo is what its pin says (change it in its own repo, then rake bundles:pull)" do
    expect(described_class.problems(File.expand_path("../..", __dir__))).to eq([])
  end

  it "has no problem and no copy without a lock, or with an empty one" do
    ["", "# only a comment\n", "bundles:\n", "bundles: {}\n"].each do |text|
      File.write(lock, text)
      expect([problems, described_class.entries(root)]).to eq([[], {}])
    end
    FileUtils.rm(lock)
    expect([problems, described_class.entries(root)]).to eq([[], {}])
  end

  it "the whole road: pull, a clean bundles:check, and after an edit the check names the repo" do
    expect(first_pull).to eq(["nah: v0.1.0 -> v0.2.0, commit #{git(repo, "rev-parse", "HEAD").strip}",
                              "  added: LICENSE, spec/nah_spec.rb", "  changed: manifest.yml, note.md",
                              "  removed: old.txt", "  left out: README.md"])
    expect(files).to eq(["LICENSE", "manifest.yml", "note.md", "spec/nah_spec.rb"])
    expect(ReleaseTools.bundles_check(root).first).to eq([])

    write(folder, "note.md", "edited here")
    expect(ReleaseTools.bundles_check(root)).to eq([["nah: its files are not those of v0.2.0 #{way_out}"], []])
  end

  describe ".pull!" do
    it "writes the lock itself: the comment, then the bundles by name" do
      write_bundle(root, "lib/samagotchi/bundles/a/", version: "0.1.0", note: "a", name: "a")
      first_pull
      release_as_a = File.join(tmp, "a-repo")
      write_bundle(release_as_a, "", version: "0.2.0", note: "a2", name: "a")
      commit(release_as_a)
      git(release_as_a, "tag", "v0.2.0")
      described_class.pull!(root, "a", "v0.2.0", repo: "file://#{release_as_a}")

      expect(File.read(lock)).to start_with("#{described_class::HEADER}bundles:\n  a:\n    repo: file://")
      expect(described_class.entries(root).keys).to eq(%w[a nah])
      expect(described_class.entries(root)["nah"].keys).to eq(%w[repo tag commit digest])
      expect(problems).to eq([])
    end

    it "takes the address of the next pull from the lock" do
      first_pull
      release("0.3.0", note: "third")
      expect(pull("v0.3.0").first).to start_with("nah: v0.2.0 -> v0.3.0, commit ")
      expect(File.read(File.join(folder, "note.md"))).to eq("third")
      expect(problems).to eq([])
    end

    it "does nothing for the locked version when the copy is good, committed or not" do
      pull("v0.2.0", repo: url)
      before = state
      expect(pull("v0.2.0")).to eq(["nah v0.2.0 is already there."])
      expect(state).to eq(before)
    end

    it "repairs a damaged copy that is committed" do
      first_pull
      write(folder, "note.md", "damaged")
      write(folder, "more.txt", "x")
      commit(root)
      expect(pull("v0.2.0")).to include("  changed: note.md", "  removed: more.txt")
      expect(problems).to eq([])
    end

    it "compares with the lock, not with a copy edited to a higher version" do
      first_pull
      write_bundle(root, "lib/samagotchi/bundles/nah/", version: "9.0.0", note: "edited")
      commit(root)
      release("0.3.0", note: "third")
      pull("v0.3.0")
      expect(problems).to eq([])
    end

    it "refuses an older version, and on a first pull the same one" do
      release("0.1.0", note: "first")
      expect_refused(/nah is at 0\.1\.0 here: a pull takes only a higher version, not v0\.1\.0/, "v0.1.0", repo: url)
      first_pull
      expect_refused(/nah is at 0\.2\.0 here/, "v0.1.0")
    end

    it "refuses a tag that moved" do
      first_pull
      release("0.2.0", note: "moved")
      expect_refused(/nah v0\.2\.0 is not what bundles\.lock\.yml has: .*A tag must never move/, "v0.2.0")
    end

    it "refuses a first pull without the address, another address later, and a bundle chi doesn't ship" do
      expect_refused(%r{needs its repo's address: rake 'bundles:pull\[nah,v0\.2\.0,https://}, "v0.2.0")
      first_pull
      expect_refused(/nah comes from #{Regexp.escape(url)} .*not from file:/, "v0.3.0", repo: "file:///elsewhere")
      expect { described_class.pull!(root, "gone", "v0.2.0", repo: url) }.to raise_error(described_class::Error, /there is no .*gone/)
    end

    it "refuses a folder with changes git doesn't have, ignored files too, but not for a .DS_Store" do
      write(folder, ".DS_Store", "x")
      write(folder, "note.md", "edited")
      write(folder, "new.txt", "x")
      write(folder, "memories/mine.md", "x")
      expect_refused(%r{commit or remove them first\): \S+nah/note\.md, \S+nah/new\.txt, \S+nah/memories/}, "v0.2.0", repo: url)

      git(root, "checkout", "-q", ".")
      FileUtils.rm_rf([File.join(folder, "new.txt"), File.join(folder, "memories")])
      pull("v0.2.0", repo: url)
      expect(problems).to eq([])
    end

    it "refuses a file this repo's git ignores" do
      release("0.3.0", note: "third", files: { "memories/a.txt" => "x" })
      expect_refused(%r{git ignores lib/samagotchi/bundles/nah/memories/a\.txt}, "v0.3.0", repo: url)
    end

    it "refuses a top-level *.md that files: doesn't list" do
      release("0.3.0", note: "third", files: { "LICENSE.md" => "free" })
      expect_refused(/nah has LICENSE\.md at the top, which its manifest's files: doesn't list/, "v0.3.0", repo: url)
    end

    it "refuses a chi that isn't released yet" do
      release("0.3.0", note: "third", extra: "requires_chi: \">= 999.0.0\"\n")
      expect_refused(/it requires chi >= 999\.0\.0/, "v0.3.0", repo: url)
    end

    it "puts the old folder back when a step of the swap fails" do
      first_pull
      release("0.3.0", note: "third")
      [folder, lock].each do |target|
        failed = false
        allow(File).to receive(:rename).and_wrap_original do |rename, from, to|
          if to == target && !failed
            failed = true
            raise Errno::EIO, to
          end
          rename.call(from, to)
        end
        before = state
        expect { pull("v0.3.0") }.to raise_error(Errno::EIO)
        expect(state).to eq(before)
      end
      expect(problems).to eq([])
    end
  end

  describe ".problems" do
    before { first_pull }

    def edit_lock
      data = YAML.safe_load_file(lock)
      yield data["bundles"]["nah"]
      File.write(lock, YAML.dump(data))
    end

    it "names a changed byte, a mode, a file too many and one missing, and is fine with a .DS_Store" do
      write(folder, ".DS_Store", "x")
      expect(problems).to eq([])
      changed = ["nah: its files are not those of v0.2.0 #{way_out}"]
      {
        -> { write(folder, "note.md", "secone") } => changed,
        -> { File.chmod(0o755, File.join(folder, "LICENSE")) } => changed,
        -> { write(folder, "more.txt", "x") } => changed,
        -> { FileUtils.rm(File.join(folder, "LICENSE")) } => changed,
        -> { write(folder, "README.md", "x") } => ["nah: README.md doesn't belong in the copy #{way_out}"],
        -> { FileUtils.rm(File.join(folder, "manifest.yml")) } => [a_string_matching(/\Anah: manifest\.yml not found/)],
        -> { write(folder, "manifest.yml", "a: [") } => [a_string_starting_with("nah: ")],
        -> { FileUtils.rm_rf(folder) } => ["nah: there is no lib/samagotchi/bundles/nah: git has it " \
                                           "(git checkout -- lib/samagotchi/bundles/nah, or from before the commit that removed it)"]
      }.each do |damage, lines|
        damage.call
        expect(problems).to match(lines)
        # The other checks would raise on some of these.
        expect(ReleaseTools.bundles_check(root)).to match([lines, []])
        git(root, "checkout", "-q", ".")
        git(root, "clean", "-fdq")
        FileUtils.chmod(0o644, File.join(folder, "LICENSE"))
        expect(problems).to eq([])
      end
    end

    it "names another tag, digest or name in the lock, and a pin that doesn't read" do
      edit_lock { |pin| pin["tag"] = "v0.2.1" }
      expect(problems).to eq(["nah: its manifest says version 0.2.0, bundles.lock.yml says v0.2.1 #{way_out}"])
      edit_lock { |pin| pin.update("tag" => "v0.2.0", "digest" => "sha256:#{"0" * 64}") }
      expect(problems).to eq(["nah: its files are not those of v0.2.0 #{way_out}"])
      edit_lock { |pin| pin.delete("commit") }
      expect(problems).to match([/\Anah: the pin has no commit/])
      File.write(lock, File.read(lock).sub("  nah:", "  own:"))
      expect(problems).to match([/\Aown: the pin has no commit/])
      ["bundles:\n<<<<<<< HEAD\n", "- nah\n", "bundles:\n  nah: v0.2.0\n", "bundles: false\n", "false\n"].each do |text|
        File.write(lock, text)
        expect(problems).to match([/\Abundles\.lock\.yml.*git has the last good one/m])
      end
    end

    it "names a copy whose manifest names another bundle" do
      write(folder, "manifest.yml", File.read(File.join(folder, "manifest.yml")).sub("name: nah", "name: own"))
      expect(problems).to eq(["nah: its manifest names the bundle \"own\" #{way_out}"])
    end
  end

  it "bundles:sha and release:bump's marker leave a copy alone, and still do our own bundles" do
    first_pull
    %w[nah own].each do |name|
      write(root, "lib/samagotchi/bundles/#{name}/note.md", "edited")
      manifest = File.join(root, "lib/samagotchi/bundles", name, "manifest.yml")
      File.write(manifest, "#{File.read(manifest)}requires_chi_next: true\n")
    end
    expect(ReleaseTools.requires_chi_next(root).keys.map { |dir| File.basename(dir) }).to eq(["own"])
    expect(ReleaseTools.stale_shas(root)).to match([/\Aown: /])
    expect(ReleaseTools.refresh_bundle_shas!(root).keys).to eq(["own/manifest.yml"])
  end
end
