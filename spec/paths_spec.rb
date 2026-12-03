# frozen_string_literal: true

require "tmpdir"
require "samagotchi/paths"
require "samagotchi/session"
require "samagotchi/log_path"

RSpec.describe Samagotchi::Paths do
  describe ".state_home" do
    it "is XDG_STATE_HOME when set, stripped" do
      expect(described_class.state_home(env: { "XDG_STATE_HOME" => " /xdg-state " })).to eq("/xdg-state")
    end

    it "falls back to ~/.local/state when XDG_STATE_HOME is unset or blank" do
      expect(described_class.state_home(env: {})).to eq(File.join(Dir.home, ".local", "state"))
      expect(described_class.state_home(env: { "XDG_STATE_HOME" => " " })).to eq(File.join(Dir.home, ".local", "state"))
    end

    it "reads ENV on every call" do
      expect(described_class.state_home).to eq(ENV.fetch("XDG_STATE_HOME"))
    end

    # A relative one is taken from the current directory, once: a command
    # run in another cwd (execute's logs, its exit_code file) still finds it.
    it "makes a relative XDG_STATE_HOME absolute, from the current directory, with no ~ expansion" do
      expect(described_class.state_home(env: { "XDG_STATE_HOME" => "rel/state" })).to eq(File.join(Dir.pwd, "rel", "state"))
      expect(described_class.state_home(env: { "XDG_STATE_HOME" => "~/s" })).to eq(File.join(Dir.pwd, "~", "s"))
      expect(described_class.state_dir(env: { "XDG_STATE_HOME" => "./s" })).to eq(File.join(Dir.pwd, "s", "samagotchi"))
    end
  end

  describe ".state_dir" do
    it "is the samagotchi folder in the state home" do
      expect(described_class.state_dir(env: { "XDG_STATE_HOME" => "/s" })).to eq("/s/samagotchi")
    end
  end

  describe ".plugins_dir" do
    it "is the plugins folder in the state dir, and makes nothing" do
      Dir.mktmpdir do |dir|
        expect(described_class.plugins_dir(env: { "XDG_STATE_HOME" => dir }))
          .to eq(File.join(dir, "samagotchi", "plugins"))
        expect(Dir.children(dir)).to eq([])
      end
    end
  end

  describe ".plugin_data_dir" do
    it "is the bundle's folder under the state dir's plugins, and makes nothing" do
      Dir.mktmpdir do |dir|
        expect(described_class.plugin_data_dir("knowledge", env: { "XDG_STATE_HOME" => dir }))
          .to eq(File.join(dir, "samagotchi", "plugins", "knowledge"))
        expect(Dir.children(dir)).to eq([])
      end
    end
  end

  describe ".config_home" do
    it "is XDG_CONFIG_HOME when set, else ~/.config" do
      expect(described_class.config_home(env: { "XDG_CONFIG_HOME" => "/c" })).to eq("/c")
      expect(described_class.config_home(env: { "XDG_CONFIG_HOME" => "" })).to eq(File.join(Dir.home, ".config"))
    end

    # One style for both defaults: the home folder is Dir.home's.
    it "falls back to ~/.config under Dir.home, as state_home does" do
      allow(Dir).to receive(:home).and_return("/home/u")
      expect(described_class.config_home(env: {})).to eq("/home/u/.config")
      expect(described_class.state_home(env: {})).to eq("/home/u/.local/state")
    end

    it "makes a relative XDG_CONFIG_HOME absolute, from the current directory" do
      expect(described_class.config_home(env: { "XDG_CONFIG_HOME" => "rel/config" })).to eq(File.join(Dir.pwd, "rel", "config"))
      expect(described_class.config_home(env: { "XDG_CONFIG_HOME" => "~/c" })).to eq(File.join(Dir.pwd, "~", "c"))
    end
  end

  describe ".absolute_xdg" do
    it "makes nonblank XDG values absolute and omits blanks" do
      env = { "XDG_STATE_HOME" => "rel/state", "XDG_CONFIG_HOME" => " " }

      expect(described_class.absolute_xdg(env: env)).to eq("XDG_STATE_HOME" => File.join(Dir.pwd, "rel", "state"))
    end

    it "can include present keys even when their values are blank" do
      env = { "XDG_STATE_HOME" => "", "XDG_CONFIG_HOME" => "rel/config" }

      expect(described_class.absolute_xdg(env: env, set: :key)).to eq(
        "XDG_STATE_HOME" => File.join(Dir.home, ".local", "state"),
        "XDG_CONFIG_HOME" => File.join(Dir.pwd, "rel", "config")
      )
    end

    it "refuses an unknown set rule" do
      expect { described_class.absolute_xdg(set: :truthy) }.to raise_error(ArgumentError, "set must be :nonblank or :key")
    end
  end

  it "gives the same folders as the modules that use it" do
    env = { "XDG_STATE_HOME" => "/s", "XDG_CONFIG_HOME" => "/c" }
    expect(Samagotchi::Session.default_state_dir(env: env)).to eq("/s/samagotchi/sessions")
    expect(Samagotchi::LogPath.default_path(env: env)).to eq("/s/samagotchi/samagotchi.log")
    expect(Samagotchi::ConfigFile.config_dir(env: env)).to eq("/c/samagotchi")
  end

  describe ".tilde" do
    it "shows the home folder as ~, a path in it as ~/…, any other as it is" do
      home = Dir.home
      expect(described_class.tilde(home)).to eq("~")
      expect(described_class.tilde("#{home}/a/b")).to eq("~/a/b")
      expect(described_class.tilde("#{home}x/a")).to eq("#{home}x/a")
      expect(described_class.tilde("/etc/a")).to eq("/etc/a")
      expect(described_class.tilde(nil)).to eq("")
    end

    it "leaves the path as it is when there's no home" do
      allow(Dir).to receive(:home).and_raise(ArgumentError, "couldn't find login name")
      expect(described_class.tilde("/u/a")).to eq("/u/a")
    end
  end
end
