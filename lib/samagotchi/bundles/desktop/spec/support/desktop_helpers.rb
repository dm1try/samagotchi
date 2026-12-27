# frozen_string_literal: true

require "samagotchi/helper_launch"
require_relative "../../scripts/command"

# A ChiDesktop::MacOS over temp folders, given what `chi bundle run` would:
# chi's own runtime.launch, and a runtime.chi of plain values (docs/plugins.md
# says what it holds).
module DesktopHelpers
  SCRIPTS = File.expand_path("../../scripts", __dir__)

  Chi = Struct.new(:argv, :env, :source_dir, keyword_init: true)

  # +argv+ and +chi_env+ are what runtime.chi says starts chi.
  def helper_of(app_dir:, support_dir:, source_dir:, env: ENV, ruby: "/opt/ruby/bin/ruby", sources_dir: SCRIPTS,
                argv: [ruby, File.join(source_dir, "bin", "chi")], chi_env: {}, **)
    chi = Chi.new(argv: argv, env: chi_env, source_dir: source_dir)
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
                                               Chi.new(argv: ["/opt/ruby/bin/ruby", "/chi/bin/chi"], env: {}, source_dir: tmp)),
                                   register: false)
  end
end
