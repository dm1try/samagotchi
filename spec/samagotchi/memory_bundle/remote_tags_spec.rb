# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/fake_executables"
require "samagotchi/installed_bundles"
require "samagotchi/memory_bundle/remote_tags"
require "socket"
require "tmpdir"

RSpec.describe Samagotchi::MemoryBundle::RemoteTags do
  let(:tmp) { Dir.mktmpdir("remote-tags") }
  let(:pids) { File.join(tmp, "pids") }

  after { FileUtils.remove_entry(tmp) }

  def record(source, version: "0.2.1", **more)
    Samagotchi::InstalledBundles::Record.parse("nah", { name: "nah", version: version, source: source, **more }, File.join(tmp, "nah"))
  end

  def tagged_repo(*tags)
    git = ["git", "-C", git_repo, "-c", "user.name=x", "-c", "user.email=x@example.invalid"]
    system(*git, "commit", "-q", "--allow-empty", "-m", "x", exception: true)
    tags.each { |tag| system(*git, "tag", "-a", "-m", tag, tag, exception: true) }
    "file://#{git_repo}"
  end

  # A git that notes its pid (and its group is that pid).
  def fake_git(body) = FakeExecutables.fake_executable(tmp, "git", "echo $$ >> '#{pids}'\n#{body}")

  def noted_pids = File.readlines(pids).map(&:to_i)

  # What the bundle at +source+ gets, as "version command", :unknown or nil.
  def answer(source, **more)
    found = described_class.new.newer(record(source, **more))
    found.is_a?(described_class::Newer) ? [found.version, found.command] : found
  end

  it "takes the highest version tag, by number, with or without a v, and no pre-release or other tag" do
    url = tagged_repo("v0.2.2", "0.10.0", "v0.9.0", "v0.11.0-rc1", "v1.0.0.pre", "v2", "release-3.0.0", "3.0.0x")
    expect(answer(url)).to eq(["0.10.0", "chi bundle upgrade nah"])
  end

  it "has nothing to say at that version, above it, or with no version tag" do
    url = tagged_repo("v0.2.1", "v0.2.0", "nightly")
    expect(answer(url)).to be_nil
    expect(answer(url, version: "0.3.0")).to be_nil
    system("git", "-C", git_repo, "tag", "-d", "v0.2.1", "v0.2.0", out: File::NULL, exception: true)
    expect(answer(url)).to be_nil
  end

  it "keeps the plain name for a branch, gives the new tag's address for a tag, and nothing for the newest tag itself" do
    url = tagged_repo("v0.2.1", "v0.2.2")
    expect(answer("#{url}#main")).to eq(["0.2.2", "chi bundle upgrade nah"])
    expect(answer("#{url}#v0.2.1")).to eq(["0.2.2", "chi bundle upgrade #{url}#v0.2.2"])
    expect(answer("#{url}#v0.2.2")).to be_nil
  end

  it "asks nothing of a dev install, a folder, an archive or an ssh address" do
    git = fake_git("exit 0")
    ["/some/folder", "/some/nah.zip", "git@example.invalid:x/nah", "ssh://example.invalid/nah", "git://example.invalid/nah", ""].each do |source|
      expect(described_class.new(git: git).newer(record(source))).to be_nil
    end
    expect(described_class.new(git: git).newer(record("https://example.invalid/nah", dev: true))).to be_nil
    expect(File.exist?(pids)).to be(false)
  end

  it "runs git with nothing to ask on: no stdin, prompt, askpass, credential window or ssh, outside any repo" do
    seen = File.join(tmp, "seen")
    git = fake_git(<<~SH)
      { echo "$GIT_TERMINAL_PROMPT|$GIT_ASKPASS|$GCM_INTERACTIVE|$GIT_ALLOW_PROTOCOL|${GIT_DIR-unset}|$(pwd)|$(wc -c | tr -d ' ')"; echo "$*"; } > '#{seen}'
    SH
    with_env("GIT_ASKPASS" => "/bin/false", "GIT_DIR" => "/nowhere") do
      expect(described_class.new(git: git).newer(record("https://example.invalid/nah#main"))).to be_nil
    end
    expect(File.readlines(seen, chomp: true)).to eq(
      ["0||never|http:https:file|unset|/|0", "-c credential.interactive=false ls-remote --tags --refs -- https://example.invalid/nah"]
    )
  end

  it "asks no question of an address that needs a login" do
    asked = File.join(tmp, "asked")
    askpass = FakeExecutables.fake_executable(tmp, "askpass", "touch '#{asked}'; echo secret")
    server = TCPServer.new("127.0.0.1", 0)
    # thread-ok: ended by the server's close below, and joined
    serving = Thread.new do
      loop do
        client = server.accept
        nil until client.gets.to_s.strip.empty?
        client.write("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        client.close
      end
    rescue IOError
      nil
    end
    with_env("GIT_ASKPASS" => askpass, "SSH_ASKPASS" => askpass, "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1") do
      expect(answer("http://127.0.0.1:#{server.addr[1]}/nah")).to eq(:unknown)
    end
    expect(File.exist?(asked)).to be(false)
  ensure
    server.close
    join!(serving, "the server")
  end

  it "doesn't know when git fails, isn't there, or an insteadOf turns the address into ssh" do
    expect(answer("file://#{tmp}/nowhere")).to eq(:unknown)
    expect(described_class.new(git: File.join(tmp, "no-git")).newer(record("https://example.invalid/nah"))).to eq(:unknown)

    ssh = FakeExecutables.fake_executable(tmp, "ssh", "echo $$ >> '#{pids}'; exit 1")
    config = File.join(tmp, "gitconfig")
    File.write(config, "[url \"ssh://example.invalid/\"]\n\tinsteadOf = https://example.invalid/\n[core]\n\tsshCommand = #{ssh}\n")
    with_env("GIT_CONFIG_GLOBAL" => config) { expect(answer("https://example.invalid/nah")).to eq(:unknown) }
    expect(File.exist?(pids)).to be(false)
  end

  describe "a git that hangs" do
    it "is stopped with all it started, one that ignores TERM and one in a group of its own too" do
      # The second child is the leader of its own group, as setsid leaves it.
      git = fake_git(<<~SH)
        trap '' TERM
        sh -c "trap '' TERM; echo \\$\\$ >> '#{pids}'; while :; do /bin/sleep 1; done" &
        "#{RbConfig.ruby}" --disable=gems -e 'Process.setpgid(0, 0); File.write(ARGV[0], Process.pid.to_s + 10.chr, mode: "a"); sleep' '#{pids}' &
        while :; do /bin/sleep 1; done
      SH
      remote = described_class.new(git: git, each_sec: 1.5)

      expect(remote.newer(record("https://example.invalid/nah"))).to eq(:unknown)
      left = noted_pids
      expect(left.size).to eq(3)
      expect(left.reject { |pid| SpecWaiting.gone_soon?(pid) }).to eq([])
      expect(SpecWaiting.gone_soon?(left.first, group: true)).to be(true)
      expect { Process.wait(left.first) }.to raise_error(Errno::ECHILD)
    end

    it "is stopped when git itself is gone and what it started still holds its output" do
      git = fake_git("sh -c \"echo \\$\\$ >> '#{pids}'; exec /bin/sleep 60\" &\nexit 0")
      expect(described_class.new(git: git, each_sec: 1).newer(record("https://example.invalid/nah"))).to eq(:unknown)
      expect(noted_pids.reject { |pid| SpecWaiting.gone_soon?(pid) }).to eq([])
    end

    it "is stopped by a Ctrl-C, which its group doesn't get" do
      git = fake_git("exec /bin/sleep 60")
      remote = described_class.new(git: git)
      allow(remote).to receive(:sleep) { raise Interrupt if File.exist?(pids) && !noted_pids.empty? }

      expect { remote.newer(record("https://example.invalid/nah")) }.to raise_error(Interrupt)
      expect(SpecWaiting.gone_soon?(noted_pids.first, group: true)).to be(true)
    end

    it "uses up the time for all: the rest are not asked" do
      git = fake_git("exec /bin/sleep 60")
      remote = described_class.new(git: git, each_sec: 0.3, total_sec: 0.4)
      answers = Array.new(4) { remote.newer(record("https://example.invalid/nah")) }

      expect(answers).to eq([:unknown] * 4)
      expect(noted_pids.size).to be_between(1, 2)
    end
  end
end
