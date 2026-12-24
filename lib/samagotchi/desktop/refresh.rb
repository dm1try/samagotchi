# frozen_string_literal: true

require_relative "macos"
require_relative "../version"

module Samagotchi
  module Desktop
    # Brings the installed helper up to date with this chi, doing only what
    # its state needs: a rebuild when its sources changed, a new launch file
    # when only the version or the settings did, else nothing. The launch
    # file's ruby, chi and PATH stay. `chi desktop refresh`, and the helper's
    # row of `chi update`.
    class Refresh
      # +from+ the app's version, +to+ the one a rebuild brings, +status+ in
      # chi update's words, +error+ the whole message of a failure.
      Result = Data.define(:from, :to, :status, :error) do
        def initialize(status:, from: nil, to: nil, error: nil) = super
        def failed? = !error.nil?
      end

      # @param helper [MacOS]
      def initialize(helper, dry_run: false)
        @helper = helper
        @dry_run = dry_run
      end

      # @yield [String] a rebuild's progress lines
      # @return [Result]
      def run(&)
        return Result.new(status: "not installed") unless @helper.installed?

        from = @helper.app_version
        problem = @helper.launch_problem
        return failed(problem, from: from) if problem
        return Result.new(from: from, status: "up to date (kept: chi #{@helper.launch_version} set it up; this chi is older)") if @helper.launch_newer?

        to = VERSION if @helper.stale?
        status = to ? rebuild(&) : refresh_launch_file
        # The terminals' warnings only: the host key ones read the Keychain.
        Result.new(from: from, to: to, status: [status, *@helper.terminal_warnings].join("; "))
      rescue MacOS::Error, SystemCallError => e
        failed(e.message, from: from, to: to)
      end

      private

      def rebuild(&)
        return "would update (rebuilds and restarts it)" if @dry_run

        @helper.upgrade(keep_launch: true, &)
        "updated (restarted)"
      end

      def refresh_launch_file
        return "up to date" unless @helper.launch_outdated?
        return "up to date (would refresh the launch file)" if @dry_run

        @helper.refresh_launch_file
        "up to date (launch file refreshed)"
      end

      # The row has the first line; a compiler's error goes on.
      def failed(message, **versions)
        Result.new(**versions, status: "failed (#{message.lines.first.to_s.strip})", error: message)
      end
    end
  end
end
