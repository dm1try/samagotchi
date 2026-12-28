# frozen_string_literal: true

require "rbconfig"
require "shellwords"
require_relative "chi_home"
require_relative "installed_gem"
require_relative "paths"

module Samagotchi
  # How to start this chi from outside a shell (an app macOS starts, a child
  # of chi's own), as one value:
  #   argv        the start of a command line; chi's own arguments go after it.
  #               The chi home's boot when there is a home (its ruby, the
  #               newest chi in its gems, whatever shell asks); else this Ruby
  #               and the gem's RubyGems wrapper (it activates the gem and
  #               outlives upgrades and `gem cleanup`), or this checkout's
  #               bin/chi. Absolute paths, no shims, which need the shell's PATH
  #   env         the variables that chi needs to find its files, where they
  #               are set: the XDG dirs, absolute (launchd starts an app in /,
  #               where a relative one would mean /<dir>), and GEM_HOME/GEM_PATH
  #               only without a chi home: the wrapper may find its gem only
  #               through them (chruby), while the home's boot sets its gem
  #               path itself and they would reach every tool its sessions
  #               run. No token and no SAMAGOTCHI_* knob
  #   source_dir  this chi's code (a checkout or the gem)
  ThisChi = Data.define(:argv, :env, :source_dir) do
    # @param home [ChiHome::Record, nil]
    def self.current(env: ENV, home: ChiHome.current)
      wrapper = InstalledGem.wrapper || File.join(InstalledGem::ROOT, "bin", "chi")
      new(argv: home ? home.boot_argv(run: ChiHome::CHI_BOOT) + ["--"] : [RbConfig.ruby, wrapper],
          env: start_env(env, home ? [] : %w[GEM_HOME GEM_PATH]), source_dir: InstalledGem::ROOT)
    end

    # How to update the chi that runs, for a line that asks for a newer one.
    # `chi update` updates the chi home, which may be another Ruby's chi.
    # @param gem_spec [Gem::Specification, nil] the installed gem (nil: a checkout)
    # @param home [ChiHome::Record, nil]
    # @return [String]
    def self.update_step(gem_spec: InstalledGem.spec, home: ChiHome.current(gem_spec: gem_spec))
      return "git pull in #{Paths.tilde(InstalledGem::ROOT)}" unless gem_spec
      return "chi update" if home.nil? || home.running_here?

      "chi update updates the chi home (#{home.ruby}), not this chi, so run #{install_step}"
    end

    # How to update the chi home's chi. `chi update` does it from any
    # installed chi and refuses from a checkout, where it is the home's own
    # gem command with the env chi update gives it: a shell's GEM_HOME would
    # send the gem elsewhere.
    # @param home [ChiHome::Record]
    # @param gem_spec [Gem::Specification, nil] the installed gem (nil: a checkout)
    # @return [String]
    def self.home_step(home, gem_spec: InstalledGem.spec)
      return "chi update" if gem_spec

      gems = ChiHome.install_env(home).slice("GEM_HOME", "GEM_PATH").map { |name, value| "#{name}=#{value.shellescape}" }
      ["env", *gems, home.gem_bin.shellescape, "install samagotchi"].join(" ")
    end

    # The gem install that updates this very chi, whatever the chi home is: its
    # Ruby's own gem command, for the shell it was typed in (whose GEM_HOME, if
    # any, is where this chi lives).
    # @return [String]
    def self.install_step = "#{ChiHome.gem_bin(nil).shellescape} install samagotchi"

    def self.start_env(env, gem_names)
      kept = (%w[XDG_CONFIG_HOME XDG_STATE_HOME] + gem_names).to_h { |name| [name, env[name].to_s] }.reject { |_, value| value.empty? }
      kept.merge(Paths.absolute_xdg(env: kept, set: :key))
    end
    private_class_method :start_env
  end
end
