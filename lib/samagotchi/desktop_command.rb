# frozen_string_literal: true

require_relative "bundle_command"
require_relative "helper_launch"

module Samagotchi
  # `chi desktop …`: the desktop bundle's own command (`chi bundle run desktop
  # …`, lib/samagotchi/bundles/desktop/scripts/), under the name it always had.
  class DesktopCommand
    def initialize(argv, stdout: $stdout, stderr: $stderr)
      @command = BundleCommand.new(["run", HelperLaunch::BUNDLE, *argv], stdout: stdout, stderr: stderr)
    end

    # @return [Integer] exit status
    def run = @command.run
  end
end
