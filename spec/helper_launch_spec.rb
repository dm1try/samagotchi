# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/helper_launch"
require "samagotchi/memory_bundle/installer"

RSpec.describe Samagotchi::HelperLaunch do
  subject(:launch) { described_class.new(env: env, sources_dir: sources) }

  let(:tmp) { Dir.mktmpdir("helper-launch") }
  let(:env) { { "HOME" => tmp } }
  let(:sources) { File.join(tmp, "src") }
  let(:ruby) { File.join(tmp, "ruby").tap { |f| File.write(f, "") && File.chmod(0o755, f) } }
  let(:chi) { File.join(tmp, "chi").tap { |f| File.write(f, "") } }
  let(:boot) { [ruby, "-e", "Gem.paths = {}; gem 'samagotchi'", "--"] }

  before do
    FileUtils.mkdir_p(sources)
    File.write(File.join(sources, "App.swift"), "// app")
    File.write(File.join(sources, "Info.plist.erb"), "<plist/>")
  end

  after { FileUtils.remove_entry(tmp) }

  def write(**fields)
    FileUtils.mkdir_p(File.dirname(launch.path))
    File.write(launch.path, JSON.generate(fields))
  end

  it "is under the env's ~/Library, with the app in its ~/Applications" do
    expect(launch.path).to eq(File.join(tmp, "Library", "Application Support", "Chi Helper", "launch.json"))
    expect(launch.app_path).to eq(File.join(tmp, "Applications", "Chi Helper.app"))
  end

  it "reads an absent or broken file as an empty one, with no problem to report" do
    expect([launch.read, launch.argv, launch.launch_problem]).to eq([{}, nil, nil])
    write
    ["{", "[1]"].each do |text|
      File.write(launch.path, text)
      expect([launch.read, launch.argv, launch.launch_problem, launch.runs?]).to eq([{}, nil, nil, false])
    end
  end

  describe "#launch_problem" do
    it "names a missing ruby or chi, and nothing for one that runs or has no usable argv" do
      write(argv: [ruby, chi])
      expect([launch.launch_problem, launch.runs?]).to eq([nil, true])
      write(argv: ["/gone/ruby", chi])
      expect(launch.launch_problem).to eq("chi not found at /gone/ruby: run chi desktop install --force " \
                                          "from the shell whose chi it should run")
      [[], [ruby, 3]].each do |argv|
        write(argv: argv)
        expect([launch.launch_problem, launch.runs?]).to eq([nil, false])
      end
    end

    it "needs an absolute ruby" do
      write(argv: ["ruby", chi])
      expect(launch.launch_problem).to eq("the launch file's ruby ruby isn't an absolute path: run chi desktop install --force")
    end

    # As ChiRunner.swift checks: "-e", the boot string and "--" are not paths.
    it "checks only the absolute paths of a chi home boot argv" do
      write(argv: boot)
      expect(launch.launch_problem).to be_nil
      write(argv: ["/gone/ruby", *boot.drop(1)])
      expect(launch.launch_problem).to start_with("chi not found at /gone/ruby:")
    end

    describe "with a chi home that can't run chi" do
      let(:empty) { File.join(tmp, "empty-gems").tap { |d| FileUtils.mkdir_p(d) } }
      let(:problem) { "the chi home it boots can't run chi (no samagotchi in the home's gems (#{empty})): chi home doctor" }

      def record_home(config_home)
        home = Samagotchi::ChiHome::Record.new(ruby: ruby, gem_home: empty, gem_path: empty, mise: nil,
                                               set_at: "t", set_by_version: "9.9.9")
        Samagotchi::ChiHome.write!(home, path: File.join(config_home, "samagotchi", "home.json"))
      end

      it "names it, from the env's ~/.config when the file bakes no config dir" do
        record_home(File.join(tmp, ".config"))
        write(argv: boot)
        expect(launch.launch_problem).to eq(problem)
      end

      it "reads it from the config dir the file bakes, not this process's" do
        config = File.join(tmp, "config")
        record_home(config)
        write(argv: boot)
        with_config_home(config) { expect(launch.launch_problem).to be_nil }
        write(argv: boot, env: { "XDG_CONFIG_HOME" => config })
        expect(launch.launch_problem).to eq(problem)
      end
    end
  end

  describe "#home_problem" do
    let(:home) do
      Samagotchi::ChiHome::Record.new(ruby: "/home/ruby", gem_home: "/home/gems", gem_path: "/home/gems",
                                      mise: nil, set_at: "t", set_by_version: "9.9.9")
    end

    def boot_of(home) = home.boot_argv(run: Samagotchi::ChiHome::CHI_BOOT) + ["--"]

    it "is nil without a launch file and for one that boots the home as it is" do
      expect(launch.home_problem(home)).to be_nil
      write(argv: boot_of(home), env: { "LANG" => "en_US.UTF-8" })
      expect(launch.home_problem(home)).to be_nil
    end

    it "says chi desktop upgrade for a [ruby, chi] argv, another home's boot, or baked GEM_*" do
      write(argv: ["/opt/ruby/bin/ruby", "/opt/ruby/bin/chi"], env: { "GEM_HOME" => "/g" })
      expect(launch.home_problem(home))
        .to eq("the desktop helper runs /opt/ruby/bin/ruby /opt/ruby/bin/chi, not the chi home's boot: chi desktop upgrade")

      write(argv: boot_of(home.with(gem_path: "/old/gems")))
      expect(launch.home_problem(home)).to eq("the desktop helper boots the chi home as it was (/home/ruby), " \
                                              "not as it is now: chi desktop upgrade")

      write(argv: boot_of(home), env: { "GEM_HOME" => "/g", "GEM_PATH" => "/g" })
      expect(launch.home_problem(home)).to eq("the desktop helper's launch file sets GEM_HOME, GEM_PATH for its " \
                                              "sessions' tools: chi desktop upgrade")
    end
  end

  it "reads this config when the dir it bakes, or ~/.config without one, is this chi's" do
    here = described_class.new(env: env.merge("XDG_CONFIG_HOME" => File.join(tmp, "config")))
    write(env: { "XDG_CONFIG_HOME" => File.join(tmp, "config") })
    expect([here.config_home, here.reads_this_config?]).to eq([File.join(tmp, "config"), true])
    write(env: {})
    expect([here.config_home, here.reads_this_config?]).to eq([File.join(tmp, ".config"), false])
  end

  describe "#stale?" do
    def installed
      FileUtils.mkdir_p(launch.app_path)
      write(argv: [ruby, chi], sources_sha: launch.sources_sha)
    end

    it "is false without the app, and for one built from these sources that runs" do
      write(argv: ["/gone/ruby"])
      expect(launch.stale?).to be(false)
      installed
      expect(launch.stale?).to be(false)
    end

    it "is true once a source or the Info.plist template changed, without a digest, or when its ruby is gone" do
      %w[App.swift Info.plist.erb].each do |name|
        installed
        File.write(File.join(sources, name), "changed")
        expect(launch.stale?).to be(true)
      end
      write(argv: [ruby, chi])
      expect(launch.stale?).to be(true)
      installed
      File.delete(ruby)
      expect(launch.stale?).to be(true)
    end

    # The sources may move to another folder: that alone rebuilds nobody's app.
    it "compares the sources by name and bytes, not by folder" do
      installed
      moved = File.join(tmp, "elsewhere")
      FileUtils.cp_r(sources, moved)
      expect(described_class.new(env: env, sources_dir: moved).stale?).to be(false)
      File.rename(File.join(moved, "App.swift"), File.join(moved, "Main.swift"))
      expect(described_class.new(env: env, sources_dir: moved).stale?).to be(true)
    end
  end

  it "without the sources knows only whether the app still runs" do
    FileUtils.mkdir_p(launch.app_path)
    write(argv: [ruby, chi], sources_sha: "any")
    bare = described_class.new(env: env)
    expect([bare.sources_sha, bare.swift_files, bare.stale?]).to eq([nil, [], false])
    write(argv: ["/gone/ruby", chi], sources_sha: "any")
    expect(bare.stale?).to be(true)
  end

  describe ".bundle_sources" do
    around { |example| with_config_home(File.join(tmp, "config")) { example.run } }

    it "is the installed desktop bundle's scripts/, nil without a bundle this chi can use" do
      expect([described_class.bundle_installed?, described_class.bundle_sources]).to eq([false, nil])

      shipped = Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR
      Samagotchi::MemoryBundle::Installer.new(source: File.join(shipped, "desktop"), name: "desktop", scope: "system", strict: true).run
      installed = described_class.new(env: env, sources_dir: described_class.bundle_sources)
      expect(installed.swift_files.map { |file| File.basename(file) }).to include("App.swift", "Panel.swift")
      expect(installed.sources_sha).to eq(described_class.new(env: env, sources_dir: File.join(shipped, "desktop", "scripts")).sources_sha)

      stub_const("Samagotchi::VERSION", "0.1.0")
      expect([described_class.bundle_installed?, described_class.bundle_sources]).to eq([true, nil])
    end
  end
end
