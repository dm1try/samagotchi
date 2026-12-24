# frozen_string_literal: true

require "samagotchi/helper_launch"
require "samagotchi/this_chi"
require_relative "../../scripts/command"

# A ChiDesktop::MacOS over temp folders, given what `chi bundle run` would
# (runtime.chi and runtime.launch are chi's own objects).
module DesktopHelpers
  SCRIPTS = File.expand_path("../../scripts", __dir__)

  # +ruby+ and +source_dir+/bin/chi are what it runs, or +chi_home+'s boot.
  def helper_of(app_dir:, support_dir:, source_dir:, env: ENV, ruby: "/opt/ruby/bin/ruby", sources_dir: SCRIPTS, chi_home: nil, **)
    chi = Samagotchi::ThisChi.current(env: env, home: chi_home).with(source_dir: source_dir)
    chi = chi.with(argv: [ruby, File.join(source_dir, "bin", "chi")]) unless chi_home
    launch = Samagotchi::HelperLaunch.new(env: env, app_dir: app_dir, support_dir: support_dir, sources_dir: sources_dir)
    ChiDesktop::MacOS.new(launch: launch, chi: chi, env: env, **)
  end

  Runtime = Struct.new(:launch, :chi) do
    def host_keys(config_home:) = []
  end

  # As the command makes it, with the config's settings.
  def configured_helper(tmp)
    env = { "HOME" => tmp }
    ChiDesktop::MacOS.from_runtime(Runtime.new(Samagotchi::HelperLaunch.new(env: env, sources_dir: SCRIPTS),
                                               Samagotchi::ThisChi.current(env: env, home: nil)), register: false)
  end
end
