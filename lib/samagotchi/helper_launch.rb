# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"
require_relative "chi_home"
require_relative "paths"
require_relative "redacted_inspect"

module Samagotchi
  # What the installed desktop helper ("Chi Helper", macOS) runs, read from
  # the launch file its installer wrote (launch.json: argv, env, the chi
  # version, the digest of the sources it was built from): whether that still
  # starts chi, boots the chi home and reads this chi's config, and whether
  # the app is behind its sources. Reads only; the file is read on each call.
  # The desktop bundle builds the app and writes the file.
  class HelperLaunch
    include RedactedInspect

    APP_NAME = "Chi Helper"
    # The bundle that builds the app and brings its sources.
    BUNDLE = "desktop"
    # Only a [ruby, chi] argv's env has them: its wrapper may find its gem
    # only through them.
    GEM_ENV = %w[GEM_HOME GEM_PATH].freeze

    attr_reader :app_dir, :support_dir

    # An argv in the chi home's boot form ([ruby, "-e", boot, "--"]).
    def self.home_boot?(argv) = argv.is_a?(Array) && argv[1] == "-e"

    # @return [Boolean] whether this machine has a desktop helper variant
    def self.supported?(host_os = RbConfig::CONFIG["host_os"]) = host_os.to_s.include?("darwin")

    def self.bundle_installed? = !bundle_standing.nil?

    # The installed desktop bundle's scripts/ (the sources a build would
    # compile), nil when it isn't installed or this chi can't use it.
    def self.bundle_sources = bundle_standing&.usable? ? InstalledBundles::Dir.new(name: BUNDLE).scripts_dir : nil

    def self.bundle_standing
      require_relative "installed_bundles"
      InstalledBundles.standing(BUNDLE)
    end
    private_class_method :bundle_standing

    # @param sources_dir [String, nil] the Swift sources and Info.plist.erb;
    #   nil: not known, so nothing is said of them (#stale?)
    def initialize(env: ENV, app_dir: nil, support_dir: nil, sources_dir: nil)
      home = env["HOME"] || Dir.home
      @env = env
      @app_dir = app_dir || File.join(home, "Applications")
      @support_dir = support_dir || File.join(home, "Library", "Application Support", APP_NAME)
      @sources_dir = sources_dir
    end

    def path = File.join(@support_dir, "launch.json")
    def app_path = File.join(@app_dir, "#{APP_NAME}.app")
    def installed? = File.directory?(app_path)

    # The app's version (the chi that built it), nil when it can't be read.
    def app_version
      plist = File.read(File.join(app_path, "Contents", "Info.plist"))
      plist[%r{<key>CFBundleShortVersionString</key>\s*<string>([^<]*)</string>}, 1]
    rescue SystemCallError
      nil
    end

    # @return [Hash] the launch file; empty when there is none, or no JSON object in it
    def read
      launch = JSON.parse(File.read(path))
      launch.is_a?(Hash) ? launch : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end

    # @return [Array<String>, nil] what it runs, nil without a usable argv
    def argv
      argv = read["argv"]
      argv if argv.is_a?(Array) && !argv.empty? && argv.all? { |path| path.is_a?(String) && !path.empty? }
    end

    # Why the launch file can't run chi any more (its ruby or chi is gone), or
    # nil: it runs, or has no usable argv (chi update writes this chi's then).
    # @return [String, nil]
    def launch_problem
      argv = self.argv
      argv && argv_problem(argv)
    end

    # A launch file whose argv runs.
    def runs? = !argv.nil? && launch_problem.nil?

    # Why the launch file doesn't boot +home+ (chi home doctor), or nil:
    # it runs [ruby, chi] (installed before the home), boots another Ruby
    # or gem path (the home was set since), or bakes GEM_HOME/GEM_PATH
    # under the home's boot. Each fixed by chi desktop upgrade. nil without
    # a launch file.
    # @param home [ChiHome::Record]
    # @return [String, nil]
    def home_problem(home)
      argv = self.argv
      return nil unless argv

      unless self.class.home_boot?(argv)
        return "the desktop helper runs #{argv.first(2).join(" ")}, not the chi home's boot: chi desktop upgrade"
      end
      unless ChiHome.real(argv[0]) == ChiHome.real(home.ruby) && argv[2].to_s.start_with?("#{home.prelude};")
        return "the desktop helper boots the chi home as it was (#{argv[0]}), not as it is now: chi desktop upgrade"
      end

      env = read["env"]
      baked = env.is_a?(Hash) ? GEM_ENV.select { |key| env.key?(key) } : []
      return nil if baked.empty?

      "the desktop helper's launch file sets #{baked.join(", ")} for its sessions' tools: chi desktop upgrade"
    end

    # The config dir the helper's chi reads (its home.json, config.yml):
    # the launch file's XDG_CONFIG_HOME when baked, else ~/.config.
    # @return [String]
    def config_home
      baked = read["env"]
      dir = baked["XDG_CONFIG_HOME"] if baked.is_a?(Hash)
      # Spelled out: Paths.config_home's ~ is this process's HOME, not @env's.
      dir.to_s.empty? ? File.join(@env["HOME"] || Dir.home, ".config") : dir
    end

    # Whether the helper's chi reads this chi's config dir (home.json,
    # config.yml): false for a run with XDG_CONFIG_HOME elsewhere (a spec,
    # a smoke run), whose home and bundles the helper never sees, though
    # its launch file sits under the real ~/Library.
    def reads_this_config?
      File.expand_path(config_home) == Paths.config_home(env: @env)
    end

    # What a build compiles: the Swift sources, then the Info.plist template.
    def swift_files = @sources_dir ? Dir[File.join(@sources_dir, "*.swift")].sort : []
    def plist_template = @sources_dir && File.join(@sources_dir, "Info.plist.erb")

    # A digest of them, by name and bytes, not by folder. The launch file
    # records the one it was built from, so a new chi rebuilds only when these
    # changed. nil without a sources_dir.
    def sources_sha
      return nil unless @sources_dir

      files = [*swift_files, plist_template]
      Digest::SHA256.hexdigest(files.map { |f| "#{File.basename(f)}\0#{File.binread(f)}" }.join("\0"))
    end

    # Whether the installed app needs a rebuild: its sources changed since the
    # build (a launch file without a digest counts as changed), or the launch
    # file's ruby or chi is gone (a Ruby upgrade moved them). Without its
    # sources (the bundle isn't installed) only the latter counts.
    def stale?
      installed? && ((!@sources_dir.nil? && read["sources_sha"] != sources_sha) || !runs?)
    end

    private

    # Why a launch argv (strings) can't run chi, or nil: its ruby isn't an
    # absolute path, an absolute path in it is gone, or it boots the chi
    # home (home.json's ruby) and the home can't boot chi
    # (ChiHome.problem). home.json is the one the helper's chi reads
    # (#config_home), not this process's. Only the absolute paths count (a
    # boot's "-e", its string and "--" are not paths), as ChiRunner.swift
    # checks.
    def argv_problem(argv)
      return "the launch file's ruby #{argv[0]} isn't an absolute path: run chi desktop install --force" unless argv[0].start_with?("/")

      missing = argv.select { |arg| arg.start_with?("/") }.reject { |path| File.exist?(path) }
      unless missing.empty?
        return "chi not found at #{missing.join(", ")}: run chi desktop install --force from the shell whose chi it should run"
      end
      return nil unless self.class.home_boot?(argv)

      home = begin
        ChiHome.read(path: ChiHome.path(env: { "XDG_CONFIG_HOME" => config_home }))
      rescue ChiHome::Invalid
        nil
      end
      why = home && ChiHome.real(home.ruby) == ChiHome.real(argv[0]) && ChiHome.problem(home)
      why ? "the chi home it boots can't run chi (#{why}): chi home doctor" : nil
    end
  end
end
