# frozen_string_literal: true

require_relative "../redacted_inspect"

module Samagotchi
  class BundleCommand
    # What a bundle's command (`chi bundle run`, the manifest's command:) reads
    # of chi: `runtime` at the top level of its script (docs/plugins.md, "A
    # terminal command"). Experimental; it only grows. Each method requires
    # what it reads when called.
    class Runtime
      include RedactedInspect

      # One API key config.yml's hosts name (api_key_env:): the variable's
      # +name+, the +hosts+ that name it, whether a chi started outside a shell
      # gets it (+state+: :keychain yes; :shell_only, set in this shell alone;
      # :unset) and the command that stores it. Never the key.
      HostKey = Data.define(:name, :hosts, :state, :store_command)

      # @param scripts_dir [String] the bundle's installed scripts/
      def initialize(scripts_dir:, env: ENV)
        @scripts_dir = scripts_dir
        @env = env
      end

      # How to start this chi from outside a shell.
      # @return [ThisChi] argv, env, source_dir
      def chi
        require_relative "../this_chi"
        @chi ||= ThisChi.current(env: @env)
      end

      # The launch file of the macOS helper app: what it runs, why that no
      # longer starts chi, whether it reads this chi's config, and whether the
      # app is behind the sources in this bundle's scripts/.
      # @return [HelperLaunch]
      def launch
        require_relative "../helper_launch"
        @launch ||= HelperLaunch.new(env: @env, sources_dir: @scripts_dir)
      end

      # The API keys the enabled hosts of a config.yml name.
      # @param config_home [String] the XDG_CONFIG_HOME that config.yml is under
      # @return [Array<HostKey>]
      def host_keys(config_home:)
        require_relative "../host_keys"
        HostKeys.listing(config_home: config_home, env: @env).map do |key|
          HostKey.new(**key, store_command: HostKeys.store_command(key[:name]))
        end
      end
    end
  end
end
