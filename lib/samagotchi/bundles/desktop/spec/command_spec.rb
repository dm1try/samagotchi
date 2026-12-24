# frozen_string_literal: true

require "stringio"
require "samagotchi/testing/rspec"
require_relative "../scripts/command"

RSpec.describe ChiDesktop::Command do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:macos) { instance_double(ChiDesktop::MacOS, warnings: []) }
  let(:made_with) { [] }
  let(:supported) { true }
  let(:key) { Struct.new(:name, :state, :store_command) }

  def run(*argv)
    factory = lambda do |register:|
      made_with << register
      macos
    end
    described_class.new(argv, stdout: out, stderr: err, platform: factory, supported: supported).run
  end

  it "prints usage for no subcommand or help" do
    expect(run).to eq(0)
    expect(out.string).to include("Usage: chi desktop <install|upgrade|refresh|uninstall|status>")
    expect(run("--help")).to eq(0)
  end

  it "refuses an unknown subcommand" do
    expect(run("frob")).to eq(2)
    expect(err.string).to include("unknown subcommand frob")
  end

  it "refuses anything but each subcommand's own flags as an unknown option, with the usage" do
    [%w[install --bogus], %w[upgrade --force], %w[install foo], %w[install --help], %w[install --force=1]].each do |argv|
      err.truncate(0)
      err.rewind
      expect(run(*argv)).to eq(2), argv.inspect
      expect(err.string).to eq("chi desktop: unknown option #{argv[1]}\n#{described_class::USAGE}"), argv.inspect
    end
  end

  context "off macOS" do
    let(:supported) { false }

    it "says macOS only and exits 1" do
      expect(run("install")).to eq(1)
      expect(err.string).to eq("chi desktop supports macOS only for now\n")
    end
  end

  describe "install" do
    it "prints warnings and progress, and registers by default" do
      allow(macos).to receive(:warnings).and_return(["from a linked git worktree"])
      expect(macos).to receive(:install).with(force: false, login: false) { |**, &blk| blk.call("building…") }
      expect(run("install")).to eq(0)
      expect(err.string).to include("warning: from a linked git worktree")
      expect(out.string).to include("building…")
      expect(made_with).to eq([true])
    end

    it "passes --login" do
      expect(macos).to receive(:install).with(force: false, login: true)
      expect(run("install", "--login")).to eq(0)
    end

    it "passes --force, and --no-register skips the system registration" do
      expect(macos).to receive(:install).with(force: true, login: false)
      expect(run("install", "--force", "--no-register")).to eq(0)
      expect(made_with).to eq([false])
    end

    it "prints an install error on one line and exits 1, without the warnings" do
      allow(macos).to receive(:warnings).and_return(["from a linked git worktree"])
      allow(macos).to receive(:install).and_raise(ChiDesktop::MacOS::Error, "already installed (0.1.1); use chi desktop upgrade")
      expect(run("install")).to eq(1)
      expect(err.string).to eq("chi desktop: already installed (0.1.1); use chi desktop upgrade\n")
    end

    it "refuses an unknown flag" do
      expect(run("install", "--bogus")).to eq(2)
      expect(err.string).to include("unknown option --bogus")
    end

    it "takes --force only on install" do
      expect(run("status", "--force")).to eq(2)
      expect(err.string).to include("unknown option --force")
    end
  end

  it "upgrade upgrades, and warns" do
    allow(macos).to receive(:warnings).and_return(["from a linked git worktree"])
    expect(macos).to receive(:upgrade).with(no_args).and_yield("installed X")
    expect(run("upgrade")).to eq(0)
    expect(out.string).to include("installed X")
    expect(err.string).to include("warning: from a linked git worktree")
  end

  it "a failed upgrade prints only its error" do
    allow(macos).to receive(:warnings).and_return(["from a linked git worktree"])
    allow(macos).to receive(:upgrade).and_raise(ChiDesktop::MacOS::Error, "chi desktop needs the Command Line Tools")
    expect(run("upgrade")).to eq(1)
    expect(err.string).to eq("chi desktop: chi desktop needs the Command Line Tools\n")
  end

  describe "refresh" do
    before do
      allow(macos).to receive_messages(installed?: true, app_version: "0.0.9", launch_problem: nil, launch_newer?: false,
                                       stale?: false, launch_outdated?: false, terminal_warnings: [])
    end

    it "changes nothing when nothing is needed, and says so" do
      expect([run("refresh"), out.string, err.string]).to eq([0, "up to date\n", ""])
      expect(made_with).to eq([true])
    end

    it "says when the app isn't installed" do
      allow(macos).to receive(:installed?).and_return(false)
      expect([run("refresh"), out.string]).to eq([0, "not installed\n"])
    end

    it "rewrites the launch file when only the settings changed; --dry-run and --no-register pass" do
      allow(macos).to receive(:launch_outdated?).and_return(true)
      expect(macos).to receive(:refresh_launch_file).once
      expect(run("refresh", "--dry-run", "--no-register")).to eq(0)
      expect(made_with).to eq([false])
      run("refresh")
      expect(out.string).to eq("up to date (would refresh the launch file)\nup to date (launch file refreshed)\n")
    end

    it "rebuilds when the sources changed, with its progress, keeping what the launch file runs; the result is last" do
      allow(macos).to receive(:stale?).and_return(true)
      expect(macos).to receive(:upgrade).with(keep_launch: true).once.and_yield("building…")
      run("refresh", "--dry-run")
      expect(run("refresh")).to eq(0)
      expect(out.string).to eq("would update (rebuilds and restarts it)\nbuilding…\nupdated (restarted)\n")
    end

    it "exits 1 with the whole error of a failed build, or of a Ruby that is gone, and prints no result" do
      allow(macos).to receive(:stale?).and_return(true)
      allow(macos).to receive(:upgrade).and_raise(ChiDesktop::MacOS::Error, "swiftc failed:\nerror: nope")
      expect([run("refresh"), out.string, err.string]).to eq([1, "", "chi desktop: swiftc failed:\nerror: nope\n"])

      allow(macos).to receive(:launch_problem).and_return("chi not found at /gone/ruby: …")
      expect(run("refresh")).to eq(1)
      expect(err.string).to end_with("chi desktop: chi not found at /gone/ruby: …\n")
    end

    it "takes no --force" do
      expect(run("refresh", "--force")).to eq(2)
    end
  end

  describe "uninstall" do
    it "says what it removed" do
      allow(macos).to receive(:uninstall).and_return(true)
      expect(run("uninstall")).to eq(0)
      expect(out.string).to include("removed Chi Helper")
    end

    it "says when nothing was installed" do
      allow(macos).to receive(:uninstall).and_return(false)
      expect(run("uninstall")).to eq(0)
      expect(out.string).to include("Chi Helper is not installed")
    end
  end

  describe "status" do
    it "says not installed and how to install" do
      allow(macos).to receive(:status).and_return(installed: false, app_path: "/A/Chi Helper.app", chi_version: "0.1.19")
      expect(run("status")).to eq(0)
      expect(out.string).to include("not installed (chi desktop install)")
    end

    it "shows matching versions, the launch file, baked dirs, Service and running" do
      allow(macos).to receive(:status).and_return(
        installed: true, app_path: "/A/Chi Helper.app", chi_version: "0.1.19", app_version: "0.1.19",
        launch_argv: ["/r/ruby", "/c/bin/chi"], launch_ok: true, baked_dirs: { "XDG_STATE_HOME" => "/s" },
        baked_path: "/opt/homebrew/bin:/usr/bin",
        service: true, running: true, login: "enabled", hotkey: { "keys" => "⌃⌥⌘N", "registered" => true }
      )
      run("status")
      expect(out.string).to include("0.1.19 (matches chi)", "/r/ruby /c/bin/chi (ok)", "XDG_STATE_HOME=/s",
                                    "registered", "running", "⌃⌥⌘N (clipboard)")
      expect(out.string).to match(/^at login\s+on$/)
      expect(out.string).to match(%r{^PATH\s+/opt/homebrew/bin:/usr/bin$})
      expect(out.string).not_to include("host keys")
    end

    it "shows a host keys row: what the helper's chi gets, and how to store a missing key" do
      allow(macos).to receive(:status).and_return(
        installed: true, app_path: "/A/Chi Helper.app", chi_version: "0.1.19", app_version: "0.1.19",
        launch_argv: ["/r/ruby", "/c/bin/chi"], launch_ok: true, baked_dirs: {}, service: true, running: true,
        login: "enabled", hotkey: nil,
        host_keys: [key.new("FW_KEY", :keychain, "store FW_KEY"),
                    key.new("WORK_KEY", :shell_only, "store WORK_KEY"),
                    key.new("LAB_KEY", :unset, "store LAB_KEY")]
      )
      run("status")
      expect(out.string).to match(/^host keys\s+FW_KEY keychain · WORK_KEY this shell only \(store WORK_KEY\) · LAB_KEY unset \(store LAB_KEY\)$/)
    end

    it "says to upgrade on a version mismatch or a stale launch file, and what's missing" do
      allow(macos).to receive(:status).and_return(
        installed: true, app_path: "/A/Chi Helper.app", chi_version: "0.1.20", app_version: "0.1.19",
        launch_argv: ["/r/ruby", "/c/bin/chi"], launch_ok: false, stale: true, baked_dirs: {},
        service: false, running: false, login: "notRegistered", hotkey: { "keys" => "⌃⌥⌘N", "registered" => false }
      )
      run("status")
      expect(out.string).to include("0.1.19 (chi is 0.1.20: chi update)",
                                    "(missing: chi desktop install --force)", "(defaults)",
                                    "(none: macOS's default; chi update fills it, chi desktop install --force changes it)",
                                    "not registered", "not running", "⌃⌥⌘N taken by another app",
                                    "off (chi desktop install --force --login)")
    end
  end

  it "says an older app is up to date when its sources didn't change" do
    allow(macos).to receive(:status).and_return(
      installed: true, app_path: "/A/Chi Helper.app", chi_version: "0.1.20", app_version: "0.1.19",
      launch_argv: ["/r/ruby", "/c/bin/chi"], launch_ok: true, stale: false, baked_dirs: {},
      service: true, running: true, login: "enabled", hotkey: nil
    )
    run("status")
    expect(out.string).to include("0.1.19 (up to date: chi 0.1.20 changed nothing in it)")
    expect(out.string).not_to include("(missing: chi desktop install --force)")
  end
end
